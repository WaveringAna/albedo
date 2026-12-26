<script lang="ts">
  import { tick } from 'svelte';
  import type { SessionQuestions } from '../runtime/questions.svelte';
  import Suggestions from './Suggestions.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Badge from '../ui/parts/Badge.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Input from '../ui/parts/Input.svelte';
  import Textarea from '../ui/parts/Textarea.svelte';

  let { questions }: { questions: SessionQuestions } = $props();

  const set = $derived(questions.activeSet);
  const total = $derived(set?.questions.length ?? 0);
  const idx = $derived(
    total > 0 ? Math.min(Math.max(0, questions.activeIdx), total - 1) : 0,
  );
  const current = $derived(set?.questions[idx] ?? null);
  const dr = $derived(
    set && current
      ? questions.draft(set.id, current.id)
      : { selected: [], custom: '', useCustom: false, note: '' },
  );
  /** The question whose empty note field is open, as `set:question`. */
  let noting = $state('');
  let noteField = $state<HTMLTextAreaElement | null>(null);
  const noteKey = $derived(`${set?.id}:${current?.id}`);
  const customChosen = $derived(
    current
      ? current.multi
        ? dr.custom.trim().length > 0
        : dr.useCustom
      : false,
  );
  const done = $derived(set ? questions.answeredCount(set) : 0);
  const heading = $derived(
    set?.title || (total === 1 ? 'Question' : `${total} questions`),
  );
  /** A set that offers sessions to start takes no answer. */
  const suggesting = $derived(!!set?.questions[0]?.options[0]?.start);
  const started = $derived(
    set?.questions[0]?.options.filter((opt) => opt.start?.state === 'started')
      .length ?? 0,
  );
  const isLast = $derived(idx >= total - 1);

  async function openNote() {
    noting = noteKey;
    await tick();
    noteField?.focus();
    noteField?.scrollIntoView({ block: 'nearest' });
  }

  // Answering moves on to the next question; the last one sends the set.
  function answer(event: SubmitEvent) {
    event.preventDefault();
    if (!set || suggesting) return;
    if (isLast) void questions.submit(set);
    else questions.activeIdx = idx + 1;
  }

  // ⌘↵ sends the whole set, before a field inside can take the key.
  function sendKey(event: KeyboardEvent) {
    if (
      !set ||
      suggesting ||
      event.key !== 'Enter' ||
      !(event.metaKey || event.ctrlKey)
    )
      return;
    event.preventDefault();
    event.stopPropagation();
    void questions.submit(set);
  }

  // ↑ ↓ walk the options and then the "something else" field, wrapping. A
  // single choice takes the option it lands on, as radios do.
  function move(form: HTMLFormElement, from: HTMLInputElement, by: number) {
    if (!set || !current) return;
    const stops = [
      ...form.querySelectorAll<HTMLInputElement>('.opt-list input'),
    ];
    const at = (stops.indexOf(from) + by + stops.length) % stops.length;
    const option = at < current.options.length ? at : -1;
    const picked =
      dr.selected.includes(option) && (current.multi || !dr.useCustom);
    if (option >= 0 && !current.multi && !picked)
      questions.pickOption(set.id, current, option);
    stops[at]?.focus();
  }

  function keydown(event: KeyboardEvent) {
    if (!set || !current) return;
    if (event.key === 'Escape') {
      event.preventDefault();
      event.stopPropagation();
      questions.collapsed = true;
      return;
    }
    const form = event.currentTarget as HTMLFormElement;
    const target = event.target as HTMLElement;
    if (target instanceof HTMLInputElement && target.closest('.opt-list')) {
      if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
        event.preventDefault();
        move(form, target, event.key === 'ArrowDown' ? 1 : -1);
        return;
      }
      if (event.key === 'Enter' && !event.isComposing) {
        event.preventDefault();
        form.requestSubmit();
        return;
      }
    }
    if (
      target.matches('textarea, input:not([type="radio"], [type="checkbox"])')
    )
      return;
    if (/^[1-9]$/.test(event.key) && current.options.length > 0) {
      const pick = Number(event.key) - 1;
      if (suggesting) {
        event.preventDefault();
        void questions.start(set, pick);
      } else if (pick < current.options.length) {
        event.preventDefault();
        questions.pickOption(set.id, current, pick);
      } else if (pick === current.options.length) {
        event.preventDefault();
        questions.activateCustom(set.id, current);
        const input = (event.currentTarget as HTMLElement).querySelector(
          `input[data-custom="${current.id}"]`,
        ) as HTMLInputElement | null;
        input?.focus();
      }
    }
  }
</script>

{#if set && current}
  {#if questions.collapsed}
    <button
      type="button"
      class="q-collapsed"
      aria-expanded="false"
      onclick={() => (questions.collapsed = false)}
    >
      <Icon name="message-circle-question" />
      <span class="q-collapsed-title">{heading}</span>
      <span class="q-collapsed-meta">
        {suggesting
          ? `${started}/${current.options.length} started`
          : `${done}/${total}`}
      </span>
      {#if questions.sets.length > 1}
        <span class="q-collapsed-meta">+{questions.sets.length - 1}</span>
      {/if}
      {#if set.blocking}
        <Badge tone="accent">waiting</Badge>
      {/if}
      <Icon name="chevron-down" size={14} class="expand" />
    </button>
  {:else}
    <!-- svelte-ignore a11y_no_noninteractive_element_interactions (keyboard shortcuts scoped to the question dock) -->
    <form
      class="q-card"
      aria-label={heading}
      onkeydowncapture={sendKey}
      onkeydown={keydown}
      onsubmit={answer}
    >
      <header class="q-head">
        <Icon name="message-circle-question" />
        <span class="q-title">{heading}</span>
        {#if questions.sets.length > 1}
          <div class="set-switch" role="group" aria-label="open question sets">
            {#each questions.sets as item, sIdx (item.id)}
              <button
                type="button"
                class="set-pill"
                aria-pressed={item.id === set.id}
                onclick={() => questions.selectSet(item.id)}
              >
                {sIdx + 1}
              </button>
            {/each}
          </div>
        {/if}
        <span class="spacer"></span>
        {#if set.blocking}
          <Badge tone="accent">waiting</Badge>
        {/if}
        <Button
          variant="ghost"
          size="sm"
          icon="chevron-down"
          label="collapse questions"
          title="Collapse (Esc)"
          class="collapse"
          onclick={() => (questions.collapsed = true)}
        />
      </header>

      {#if suggesting}
        <Suggestions {questions} {set} />
      {:else if total > 1}
        <div class="q-tabs" role="tablist" aria-label="questions">
          {#each set.questions as item, qIdx (item.id)}
            <button
              type="button"
              role="tab"
              aria-selected={qIdx === idx}
              class="q-tab"
              onclick={() => (questions.activeIdx = qIdx)}
            >
              <span
                class="state-dot"
                class:answered={questions.isAnswered(set.id, item)}
              ></span>
              {item.label}
            </button>
          {/each}
        </div>
      {/if}

      {#if !suggesting}
        <div class="q-body nowheel holds-wheel">
          <fieldset class="q-fields">
            <legend class="q-prompt">{current.question}</legend>
            {#if current.options.length === 0}
              <Textarea
                rows={2}
                aria-label={current.question}
                placeholder={current.placeholder || 'Your answer…'}
                value={dr.custom}
                disabled={questions.submitting}
                oninput={(e) =>
                  questions.setCustom(
                    set.id,
                    current,
                    (e.currentTarget as HTMLTextAreaElement).value,
                  )}
              />
            {:else}
              <div class="opt-list">
                {#each current.options as opt, oIdx (oIdx)}
                  {@const chosen =
                    dr.selected.includes(oIdx) &&
                    (current.multi || !dr.useCustom)}
                  {@const isRec = current.recommended.includes(oIdx)}
                  <label class="opt-row" class:chosen>
                    <input
                      type={current.multi ? 'checkbox' : 'radio'}
                      class="opt-ctrl"
                      class:multi={current.multi}
                      name="{set.id}:{current.id}"
                      checked={chosen}
                      disabled={questions.submitting}
                      onclick={() =>
                        questions.pickOption(set.id, current, oIdx)}
                    />
                    <span class="opt-main">
                      <span class="opt-top">
                        <span class="opt-label">{opt.label}</span>
                        {#if isRec}
                          <Badge tone="accent">recommended</Badge>
                        {/if}
                      </span>
                      {#if opt.description}
                        <span class="opt-desc">{opt.description}</span>
                      {/if}
                    </span>
                    {#if oIdx < 9}<kbd class="key" aria-hidden="true">
                        {oIdx + 1}
                      </kbd>{/if}
                  </label>
                {/each}

                <div class="custom-row" class:chosen={customChosen}>
                  <span
                    class="opt-ctrl"
                    class:multi={current.multi}
                    aria-hidden="true"
                  ></span>
                  <Input
                    data-custom={current.id}
                    aria-label="something else"
                    value={dr.custom}
                    disabled={questions.submitting}
                    placeholder={current.placeholder || 'Something else…'}
                    onfocus={() => questions.activateCustom(set.id, current)}
                    oninput={(e) =>
                      questions.setCustom(
                        set.id,
                        current,
                        (e.currentTarget as HTMLInputElement).value,
                      )}
                  />
                </div>
              </div>
            {/if}
          </fieldset>
          {#if current.options.length > 0}
            {#if dr.note || noting === noteKey}
              <Textarea
                rows={2}
                aria-label="note"
                placeholder="A note with your answer, or on its own"
                value={dr.note}
                disabled={questions.submitting}
                bind:element={noteField}
                oninput={(e) =>
                  questions.setNote(
                    set.id,
                    current.id,
                    (e.currentTarget as HTMLTextAreaElement).value,
                  )}
              />
            {:else}
              <Button
                variant="ghost"
                icon="pencil"
                class="add-note"
                disabled={questions.submitting}
                onclick={openNote}
              >
                add a note
              </Button>
            {/if}
          {/if}

          {#if questions.error}
            <p class="q-error" role="alert">{questions.error}</p>
          {/if}
        </div>
      {/if}

      <footer class="q-foot">
        {#if questions.isAnswered(set.id, current)}
          <Button
            variant="ghost"
            disabled={questions.submitting}
            onclick={() => questions.clearQuestion(set.id, current.id)}
          >
            clear
          </Button>
        {/if}
        <Button
          variant="ghost"
          disabled={questions.submitting}
          onclick={() => void questions.dismiss(set)}
        >
          {suggesting ? 'dismiss all' : 'dismiss'}
        </Button>
        {#if !suggesting}
          <span class="spacer"></span>
          {#if !isLast}
            <Button
              disabled={questions.submitting}
              onclick={() => (questions.activeIdx = idx + 1)}
            >
              {questions.isAnswered(set.id, current) ? 'next' : 'skip'}
              <Icon name="arrow-right" size={14} />
            </Button>
          {/if}
          <Button
            variant="primary"
            busy={questions.submitting}
            disabled={questions.submitting}
            onclick={() => void questions.submit(set)}
          >
            send
            <kbd class="send-key" aria-hidden="true">⌘↵</kbd>
          </Button>
        {/if}
      </footer>
    </form>
  {/if}
{/if}

<style>
  /* Folded, the question waits as one line in the questionnaire's tint. */
  .q-collapsed {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    width: 100%;
    height: var(--h-lg);
    margin-bottom: var(--space-4);
    padding: 0 10px;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-xl) * var(--canvas-scale));
    text-align: start;
    background: var(--tint);
    border: 0;
    border-radius: var(--r-lg);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  .q-collapsed:hover {
    background: color-mix(in oklab, var(--tint), var(--text) 4%);
  }
  .q-collapsed-title {
    min-width: 0;
    overflow: hidden;
    color: var(--text);
    font-weight: var(--weight-medium);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .q-collapsed-meta {
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  /* Its ink keeps 10px from every edge, as the bar's height does. */
  .q-collapsed > :global(.icon:first-child) {
    margin-inline: -1.62px -1.55px;
  }
  .q-collapsed :global(.expand) {
    margin-inline: auto -2.64px;
    transform: rotate(180deg);
  }

  /* The questionnaire: albedo asking, in the tint, choices lifted on it. It
     is part of the chat, so all of its text is the chat's size. */
  .q-card {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
    width: 100%;
    margin-bottom: var(--space-4);
    padding: var(--space-6);
    font-size: calc(var(--type-xl) * var(--canvas-scale));
    background: var(--tint);
    border-radius: var(--r-xl);
  }
  /* The header's ink keeps the card's 16px inset: the 24px collapse button
     overhangs the 20px badge row, and the glyphs hang by their blank. */
  .q-head {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    min-height: 20px;
    color: var(--muted);
  }
  .q-head > :global(.icon) {
    margin-inline: -1.62px -1.55px;
  }
  .q-title {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .set-switch {
    display: inline-flex;
    gap: var(--space-1);
  }
  .set-pill {
    min-width: var(--h-xs);
    height: var(--h-xs);
    padding: 0 6px;
    color: var(--muted);
    font: inherit;
    font-variant-numeric: tabular-nums;
    background: transparent;
    border: 0;
    border-radius: var(--r-full);
    cursor: pointer;
  }
  .set-pill:hover {
    color: var(--text);
    background: var(--hover);
  }
  .set-pill[aria-pressed='true'] {
    color: var(--text);
    background: var(--raised);
    box-shadow: var(--rise);
  }
  .q-head :global(.collapse) {
    margin-block: -2px;
    margin-inline-end: calc(-1 * var(--inset) - 3.64px);
  }

  /* The questions of a set, as a small segmented row. */
  .q-tabs {
    display: flex;
    align-self: flex-start;
    gap: var(--space-1);
    max-width: 100%;
    height: var(--h-sm);
    padding: 2px;
    overflow-x: auto;
    background: var(--field);
    border-radius: var(--r-md);
    box-shadow: var(--sunk);
    scrollbar-width: none;
  }
  .q-tabs::-webkit-scrollbar {
    display: none;
  }
  .q-tab {
    display: inline-flex;
    align-items: center;
    gap: var(--space-3);
    height: 100%;
    padding: 0 var(--space-4);
    color: var(--muted);
    font: inherit;
    font-weight: var(--weight-medium);
    white-space: nowrap;
    background: none;
    border: 0;
    border-radius: var(--r-xs);
    cursor: pointer;
    transition:
      color var(--dur-quick) ease,
      background-color var(--dur-quick) ease;
  }
  .q-tab:hover {
    color: var(--text);
  }
  .q-tab[aria-selected='true'] {
    color: var(--text);
    background: var(--raised);
    box-shadow: var(--rise);
  }
  .state-dot {
    width: 6px;
    height: 6px;
    border-radius: 50%;
    box-shadow: inset 0 0 0 1.5px var(--faint);
  }
  .state-dot.answered {
    background: var(--success);
    box-shadow: none;
  }

  .q-body {
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
    max-height: min(480px, 50vh);
    margin: -4px;
    padding: 4px;
    overflow-y: auto;
  }
  .q-fields {
    min-width: 0;
    margin: 0;
    padding: 0;
    border: 0;
  }
  /* The legend sits outside the fieldset's flow, so it carries the body's
     gap below it as well as its own. */
  .q-prompt {
    width: 100%;
    margin: 0 0 calc(2 * var(--space-3));
    padding: 0;
    color: var(--text);
    font-weight: var(--weight-medium);
    text-wrap: pretty;
  }

  .opt-list {
    display: grid;
    gap: var(--space-3);
  }
  /* A choice: a lifted card, ringed in the accent once chosen. */
  .opt-row,
  .custom-row {
    display: flex;
    align-items: flex-start;
    gap: var(--space-4);
    width: 100%;
    padding: 10px 12px;
    color: var(--text);
    font: inherit;
    text-align: start;
    background: var(--raised);
    border: 0;
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
    transition: box-shadow var(--dur-quick) ease;
  }
  .opt-row {
    cursor: pointer;
  }
  .opt-row:has(:disabled) {
    opacity: 0.5;
    cursor: not-allowed;
  }
  /* The radio takes the focus; the whole choice shows the ring. */
  .opt-row:has(:focus-visible) {
    outline: var(--ring);
    outline-offset: var(--ring-offset);
  }
  .opt-row.chosen,
  .custom-row.chosen {
    box-shadow: inset 0 0 0 1.5px var(--accent);
  }
  .custom-row {
    align-items: center;
    padding-block: 6px;
  }
  .custom-row :global(.input) {
    flex: 1;
    min-width: 0;
  }
  /* A radio, or a box for a question that takes several answers. */
  .opt-ctrl {
    appearance: none;
    display: inline-grid;
    flex: none;
    place-items: center;
    width: 16px;
    height: 16px;
    margin: 1.5px 0 0;
    cursor: inherit;
    background: var(--raised);
    border-radius: 50%;
    box-shadow: inset 0 0 0 1.5px var(--edge);
    transition:
      background-color var(--dur-quick) ease,
      box-shadow var(--dur-quick) ease;
  }
  .custom-row .opt-ctrl {
    margin-top: 0;
  }
  .opt-ctrl:focus-visible {
    outline: none;
  }
  .opt-ctrl.multi {
    border-radius: var(--r-xs);
  }
  .chosen .opt-ctrl {
    background: var(--on-accent);
    box-shadow: inset 0 0 0 5px var(--accent);
  }
  .chosen .opt-ctrl.multi {
    background: var(--accent);
    box-shadow: none;
  }
  .chosen .opt-ctrl.multi::before {
    content: '';
    width: 10px;
    height: 10px;
    background: var(--on-accent);
    mask: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='black' stroke-width='4' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M20 6 9 17l-5-5'/%3E%3C/svg%3E")
      center / contain no-repeat;
  }
  .opt-main {
    display: flex;
    flex: 1;
    flex-direction: column;
    min-width: 0;
  }
  .opt-top {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-3);
  }
  .opt-desc {
    color: var(--muted);
  }
  .key {
    align-self: center;
    margin-inline-start: auto;
  }
  .q-error {
    margin: 0;
    color: var(--danger);
  }

  .q-foot {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
  }
  .q-foot > :global(.btn:first-child) {
    margin-inline-start: calc(-1 * var(--inset));
  }
  /* Text buttons side by side keep 16px between their words. */
  .q-foot :global(.btn[data-variant='ghost'] + .btn[data-variant='ghost']) {
    margin-inline-start: -16px;
  }
  .q-card :global(.btn:not(.collapse)),
  .q-card :global(.input),
  .q-card :global(.textarea) {
    font-size: inherit;
  }
  .q-body > :global(.add-note) {
    align-self: flex-start;
    margin-inline-start: calc(-1 * var(--inset));
  }
  .spacer {
    flex: 1;
  }
  .send-key {
    color: var(--on-accent);
    background: rgb(255 255 255 / 0.18);
    box-shadow: none;
  }

  @media (max-width: 760px) {
    .opt-row,
    .custom-row {
      min-height: 44px;
    }
    .key,
    .send-key {
      display: none;
    }
  }
</style>
