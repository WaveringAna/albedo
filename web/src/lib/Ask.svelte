<script lang="ts">
  import type { Session } from './api';
  import { sessions } from './sessions/sessions.svelte';
  import { ago } from './ui/format';
  import type { Need } from './sessions/triage';
  import Button from './ui/parts/Button.svelte';

  // A chat that waits on you (triage.ts), as a card: its name, why it waits,
  // its own last words, and for a question a yes and a no to send straight
  // back. The phone's list and the sessions rail on a touch screen both show
  // it, so the answer is one tap away on every size. `dense` is the rail's
  // narrower cut.
  let {
    session,
    need,
    current = false,
    dense = false,
    onopen,
    onanswer,
  }: {
    session: Session;
    need: Need;
    current?: boolean;
    dense?: boolean;
    onopen: () => void;
    onanswer: (text: string) => void;
  } = $props();
  const name = $derived(sessions.mesh.title(session.id, session.name));
</script>

<article
  class="ask"
  class:blocked={need.kind === 'blocked'}
  class:current
  class:dense
>
  <button class="open" onclick={onopen}>
    <span class="head">
      <span class="name">{name}</span>
      <span class="when">{ago(session.activity_at)}</span>
    </span>
    {#if need.kind === 'blocked'}
      <span class="flag">blocked</span>
    {:else if need.kind === 'reply'}
      <span class="flag">new reply</span>
    {/if}
    {#if need.text}<span class="said">{need.text}</span>{/if}
  </button>
  {#if need.kind === 'question'}
    <div class="answers">
      <Button
        size={dense ? 'md' : 'lg'}
        aria-label="answer yes to {name}"
        onclick={() => onanswer('yes')}
      >
        yes
      </Button>
      <Button
        size={dense ? 'md' : 'lg'}
        aria-label="answer no to {name}"
        onclick={() => onanswer('no')}
      >
        no
      </Button>
      <Button
        variant="ghost"
        size={dense ? 'md' : 'lg'}
        class="other"
        onclick={onopen}
      >
        reply…
      </Button>
    </div>
  {/if}
</article>

<style>
  /* A chat that waits on you: its own words, and the answer within reach of
     the thumb. The card is a step warmer than a tile, so it reads first. */
  .ask {
    margin-bottom: var(--space-4);
    overflow: hidden;
    background: var(--tint);
    border-radius: var(--r-xl);
  }
  .ask.blocked {
    background: var(--danger-soft);
  }
  .ask.current {
    box-shadow: inset 0 0 0 1.5px var(--accent);
  }
  .ask .open {
    display: grid;
    gap: var(--space-3);
    width: 100%;
    padding: 14px var(--space-6);
    color: var(--text);
    font: inherit;
    text-align: left;
    background: none;
    border: 0;
    cursor: pointer;
  }
  .ask .open:active {
    background: var(--pressed);
  }
  .head {
    display: flex;
    align-items: baseline;
    gap: var(--space-5);
  }
  .head .name {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    font-size: calc(var(--type-xl) * var(--ui-scale));
    font-weight: var(--weight-medium);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .flag {
    justify-self: start;
    color: var(--accent);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .blocked .flag {
    color: var(--danger);
  }
  .said {
    display: -webkit-box;
    overflow: hidden;
    color: color-mix(in oklab, var(--text) 88%, var(--surface));
    font-size: calc(var(--type-lg) * var(--ui-scale));
    line-height: 1.45;
    white-space: pre-line;
    -webkit-line-clamp: 4;
    line-clamp: 4;
    -webkit-box-orient: vertical;
  }
  /* Yes and no are peers, so they share one weight; the card's ink keeps
     its inset on every side, reply… hanging into it by its own. */
  .answers {
    display: flex;
    gap: var(--space-4);
    padding: 0 var(--space-6) var(--space-6);
  }
  /* Thumb-sized, and no wider than a thumb wants on a phone turned sideways. */
  .answers > :global(.btn) {
    flex: 1;
    max-width: 180px;
  }
  .answers > :global(.other) {
    flex: none;
    margin-inline-end: calc(-1 * var(--inset));
  }
  .when {
    flex: none;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  /* The rail's cut: a size down, three lines of words, buttons that still
     take a finger. */
  .dense {
    border-radius: var(--r-lg);
  }
  .dense .open {
    gap: var(--space-2);
    padding: 11px 12px 12px;
  }
  .dense .head .name {
    font-size: calc(var(--type-lg) * var(--ui-scale));
  }
  .dense .said {
    font-size: calc(var(--type-md) * var(--ui-scale));
    -webkit-line-clamp: 3;
    line-clamp: 3;
  }
  .dense .answers {
    gap: var(--space-3);
    padding: 0 var(--space-5) var(--space-5);
  }
  /* A phone on its side has about 390px of height: two lines of words keep
     more than one card in view. */
  @media (max-height: 500px) {
    .dense .open {
      padding: 8px 12px;
    }
    .dense .said {
      -webkit-line-clamp: 2;
      line-clamp: 2;
    }
  }
</style>
