<!--
  Sessions an agent suggested. Pressing a row has the daemon start that
  session as the agent defined it, with no turn between. Beside it the person
  can dismiss it, or write a note that goes with the start, with the dismissal,
  or to the agent alone.
-->
<script lang="ts">
  import { tick } from 'svelte';
  import type { QuestionSet } from '../api';
  import type { SessionQuestions } from '../runtime/questions.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import { homePath } from '../ui/format';
  import Button from '../ui/parts/Button.svelte';
  import Textarea from '../ui/parts/Textarea.svelte';

  let { questions, set }: { questions: SessionQuestions; set: QuestionSet } =
    $props();

  /** The suggestion whose note is open, as `set:index`. */
  let noting = $state('');
  let noteField = $state<HTMLTextAreaElement | null>(null);

  const rows = $derived(
    (set.questions[0]?.options ?? []).flatMap((option, index) => {
      const start = option.start;
      if (!start) return [];
      const key = `${set.id}:${index}`;
      const asked = questions.starting.includes(key);
      return [
        {
          index,
          key,
          name: option.label,
          description: option.description,
          state: asked && start.state !== 'started' ? 'starting' : start.state,
          error: start.error,
          sent: start.note,
          note: questions.draft(set.id, String(index)).note,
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

  async function toggleNote(key: string) {
    noting = noting === key ? '' : key;
    await tick();
    noteField?.focus();
    noteField?.closest('.suggestion')?.scrollIntoView({ block: 'nearest' });
  }

  async function reply(index: number, decline: boolean) {
    await questions.reply(set, index, decline);
    if (!questions.error) noting = '';
  }
</script>

<ul class="suggestions nowheel holds-wheel">
  {#each rows as row (row.index)}
    {@const settled = row.state === 'starting' || row.state === 'started'}
    <li class="suggestion" data-state={row.state}>
      <div class="row">
        <button
          type="button"
          class="start"
          aria-disabled={settled}
          onclick={() => void questions.start(set, row.index)}
        >
          <span class="main">
            <span class="name">{row.name}</span>
            {#if row.state === 'failed'}
              <span class="failed" role="alert">
                {row.error || 'it did not start'}. try again?
              </span>
            {:else if row.description}
              <span class="detail">{row.description}</span>
            {/if}
            {#if row.sent}
              <span class="detail">your note: {row.sent}</span>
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
                working
              </span>
            {:else if row.state === 'declined'}
              dismissed
            {:else}
              <Icon
                name={row.state === 'failed' ? 'refresh-cw' : 'arrow-right'}
              />
            {/if}
          </span>
        </button>
        {#if !settled}
          <Button
            variant="ghost"
            icon="pencil"
            label="write a note about {row.name}"
            title="Note"
            pressed={noting === row.key}
            onclick={() => void toggleNote(row.key)}
          />
          {#if row.state !== 'declined'}
            <Button
              variant="ghost"
              icon="x"
              label="dismiss {row.name}"
              title="Dismiss"
              onclick={() => void reply(row.index, true)}
            />
          {/if}
        {/if}
      </div>
      {#if noting === row.key && !settled}
        <div class="note">
          <Textarea
            rows={2}
            aria-label="note about {row.name}"
            placeholder="Anything to add?"
            value={row.note}
            bind:element={noteField}
            oninput={(e) =>
              questions.setNote(
                set.id,
                String(row.index),
                (e.currentTarget as HTMLTextAreaElement).value,
              )}
          />
          <div class="note-foot">
            <Button
              variant="ghost"
              disabled={!row.note.trim()}
              onclick={() => void reply(row.index, false)}
            >
              just send the note
            </Button>
            <Button
              variant="ghost"
              disabled={!row.note.trim()}
              onclick={() => void reply(row.index, true)}
            >
              dismiss with the note
            </Button>
            <Button
              variant="primary"
              disabled={!row.note.trim()}
              onclick={() => void questions.start(set, row.index)}
            >
              start with the note
            </Button>
          </div>
        </div>
      {/if}
    </li>
  {/each}
</ul>
{#if questions.error}
  <p class="failed" role="alert">{questions.error}</p>
{/if}

<style>
  .suggestions {
    display: grid;
    /* a long path is cut short instead of widening every row past the dock */
    grid-template-columns: minmax(0, 1fr);
    gap: var(--space-3);
    max-height: min(480px, 50vh);
    margin: -4px;
    padding: 4px;
    overflow-y: auto;
    list-style: none;
  }
  .suggestion {
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
  }
  .suggestion:is([data-state='starting'], [data-state='started']) {
    background: transparent;
    box-shadow: none;
  }
  .row {
    display: flex;
    align-items: center;
    padding-inline-end: var(--space-3);
  }
  .suggestion:is([data-state='starting'], [data-state='started']) .row {
    padding-inline-end: 0;
  }
  .start {
    display: flex;
    flex: 1;
    align-items: center;
    gap: var(--space-5);
    min-width: 0;
    padding: 10px 12px;
    color: var(--text);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-lg);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  .start:hover {
    background: var(--hover);
  }
  .start:focus-visible {
    outline: var(--ring);
    outline-offset: var(--ring-offset);
  }
  .start[aria-disabled='true'] {
    background: none;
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
  .suggestion:is(
      [data-state='starting'],
      [data-state='started'],
      [data-state='declined']
    )
    .name {
    color: var(--muted);
  }
  .detail,
  .settings,
  .failed {
    margin: 0;
    color: var(--muted);
    text-wrap: pretty;
    overflow-wrap: anywhere;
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
  .note {
    display: grid;
    gap: var(--space-3);
    padding: 0 12px 10px;
  }
  .note-foot {
    display: flex;
    flex-wrap: wrap;
    justify-content: flex-end;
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
