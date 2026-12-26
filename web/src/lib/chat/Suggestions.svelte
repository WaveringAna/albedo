<!--
  Sessions an agent suggested. Each row is a button: choosing it has the
  daemon start that session as the agent defined it, with no turn between.
-->
<script lang="ts">
  import type { QuestionSet } from '../api';
  import type { SessionQuestions } from '../runtime/questions.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import { homePath } from '../ui/format';

  let { questions, set }: { questions: SessionQuestions; set: QuestionSet } =
    $props();

  const rows = $derived(
    (set.questions[0]?.options ?? []).flatMap((option, index) => {
      const start = option.start;
      if (!start) return [];
      const asked = questions.starting.includes(`${set.id}:${index}`);
      return [
        {
          index,
          name: option.label,
          description: option.description,
          state: asked && start.state !== 'started' ? 'starting' : start.state,
          error: start.error,
          settings: [
            start.model,
            start.effort,
            start.tier,
            start.cwd && homePath(start.cwd),
            start.worktree && 'new worktree',
          ]
            .filter(Boolean)
            .join(' · '),
        },
      ];
    }),
  );
</script>

<ul class="suggestions nowheel holds-wheel">
  {#each rows as row (row.index)}
    <li>
      <button
        type="button"
        class="suggestion"
        data-state={row.state}
        aria-disabled={row.state === 'starting' || row.state === 'started'}
        onclick={() => void questions.start(set, row.index)}
      >
        <span class="main">
          <span class="name">{row.name}</span>
          {#if row.state === 'failed'}
            <span class="failed" role="alert">
              {row.error || 'it did not start'}. try again?
            </span>
          {:else if row.description}
            <span class="description">{row.description}</span>
          {/if}
          <span class="settings">{row.settings}</span>
        </span>
        <span class="state" role="status">
          {#if row.state === 'started'}
            <Icon name="check" /><span class="sr-only">started</span>
          {:else if row.state === 'starting'}
            <span class="turning"><Icon name="loader" /></span><span
              class="sr-only"
            >
              starting
            </span>
          {:else}
            <Icon
              name={row.state === 'failed' ? 'refresh-cw' : 'arrow-right'}
            />
          {/if}
        </span>
      </button>
    </li>
  {/each}
</ul>
{#if questions.error}
  <p class="failed" role="alert">{questions.error}</p>
{/if}

<style>
  .suggestions {
    display: grid;
    gap: var(--space-3);
    max-height: 340px;
    margin: -4px;
    padding: 4px;
    overflow-y: auto;
    list-style: none;
  }
  .suggestion {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    width: 100%;
    padding: 10px 12px;
    color: var(--text);
    font: inherit;
    text-align: start;
    background: var(--raised);
    border: 0;
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  .suggestion:hover {
    background: color-mix(in oklab, var(--raised), var(--text) 4%);
  }
  .suggestion:focus-visible {
    outline: var(--ring);
    outline-offset: var(--ring-offset);
  }
  .suggestion[aria-disabled='true'] {
    background: transparent;
    box-shadow: none;
    cursor: default;
  }
  .main {
    display: flex;
    flex: 1;
    flex-direction: column;
    min-width: 0;
  }
  .name {
    font-weight: var(--weight-medium);
  }
  .suggestion[aria-disabled='true'] .name {
    color: var(--muted);
  }
  .description,
  .settings,
  .failed {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    text-wrap: pretty;
  }
  .settings {
    overflow: hidden;
    color: var(--faint);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .failed {
    color: var(--danger);
  }
  .state {
    display: inline-flex;
    flex: none;
    color: var(--muted);
  }
  .suggestion[data-state='started'] .state {
    color: var(--success);
  }
  .turning {
    display: inline-flex;
    animation: turn 1s linear infinite;
  }
  @keyframes turn {
    to {
      transform: rotate(1turn);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .turning {
      animation: none;
    }
  }
</style>
