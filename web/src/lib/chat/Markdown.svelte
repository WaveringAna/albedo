<script lang="ts">
  import { getContext } from 'svelte';
  import { sessionKey } from '../api/transport';
  import { stateOf } from '../sessions/agents';
  import { sessions } from '../sessions/sessions.svelte';
  import { liveFramesEnabled, type LiveFrame } from '../ui/foundation/liveText';
  import { announce } from '../ui/foundation/announce';
  import {
    linkedSessions,
    markdownView,
    markSessionLinks,
    renderDocument,
  } from '../ui/markdown';
  import { modelName } from '../ui/modelEffort';

  // `streaming` is a reply still arriving: unfinished emphasis, links and
  // code show finished, and only the changed end is redrawn. `changed`
  // renders a whole document opened as a file: its blocks carry their lines,
  // and the ones with a changed line are marked.
  let {
    text,
    changed,
    streaming = false,
    frame,
  }: {
    text: string;
    changed?: ReadonlySet<number>;
    streaming?: boolean;
    frame?: LiveFrame;
  } = $props();
  let element = $state<HTMLElement>();
  let view = $state.raw<ReturnType<typeof markdownView>>();

  $effect(() => {
    if (!element || changed) return;
    const made = markdownView(element);
    view = made;
    return () => {
      made.destroy();
      view = undefined;
    };
  });

  $effect(() => {
    view?.update(text, streaming);
  });

  // After the DOM update above. Depend on the probe's identity, not text:
  // another delta must not cancel the two frames already in flight.
  if (liveFramesEnabled) {
    const probe = $derived(frame);
    $effect(() => {
      if (view) return probe?.rendered();
    });
  }

  $effect(() => {
    if (element && changed) return renderDocument(element, text, changed);
  });

  // Links to sessions follow their sessions, long after the message is written.
  // This runs after the text is drawn above, which may have replaced them.
  const machine = getContext<string>('chat-machine') ?? '';
  let linked = $state.raw<string[]>([]);
  $effect(() => {
    void changed;
    linked =
      element && text.includes('session:') ? linkedSessions(element) : [];
  });
  $effect(() => {
    for (const id of linked) void sessions.ensure(sessionKey(machine, id));
  });
  $effect(() => {
    if (!element || !linked.length) return;
    const known = sessions.byId;
    markSessionLinks(element, (id) => {
      const session = known.get(sessionKey(machine, id));
      return (
        session && {
          state: session.status.blocking_reason ? 'blocked' : stateOf(session),
          model: session.model ? modelName({ id: session.model }) : '',
        }
      );
    });
  });
  // A session's link has no address: the chat around it opens the session.
  function stay(event: MouseEvent) {
    if ((event.target as Element | null)?.closest('a[data-session]'))
      event.preventDefault();
  }

  // Words writes "Copied" on a code block's button once the clipboard has
  // the code; a screen reader is told as well.
  function copied(event: MouseEvent) {
    const button = (event.target as Element | null)?.closest(
      'button[data-code-action="copy"]',
    );
    if (!button) return;
    const watch = new MutationObserver(() => {
      if (button.textContent !== 'Copied') return;
      watch.disconnect();
      announce('copied');
    });
    watch.observe(button, { childList: true, characterData: true });
    setTimeout(() => watch.disconnect(), 2000);
  }
  $effect(() => {
    const root = element;
    root?.addEventListener('click', copied);
    root?.addEventListener('click', stay);
    return () => {
      root?.removeEventListener('click', copied);
      root?.removeEventListener('click', stay);
    };
  });
</script>

<!-- markdown.ts keeps raw HTML and unsafe links out of what it renders. -->
<div class="markdown" bind:this={element}></div>

<style>
  .markdown {
    overflow-wrap: anywhere;
  }
  .markdown :global(:first-child) {
    margin-top: 0;
  }
  .markdown :global(:last-child) {
    margin-bottom: 0;
  }
  .markdown :global(p),
  .markdown :global(ul),
  .markdown :global(ol),
  .markdown :global(pre),
  .markdown :global(blockquote),
  .markdown :global(table) {
    margin: 0 0 0.75em;
  }
  .markdown :global(ul),
  .markdown :global(ol) {
    padding-left: 1.4em;
  }
  .markdown :global(li + li) {
    margin-top: 0.25em;
  }
  .markdown :global(li::marker) {
    color: var(--muted);
  }
  /* Headings scale from the text around them, so a trace's stay small. */
  .markdown :global(h1),
  .markdown :global(h2),
  .markdown :global(h3),
  .markdown :global(h4) {
    margin: 1.3em 0 0.5em;
    font-size: 1em;
    font-weight: var(--weight-strong);
    line-height: 1.25;
  }
  .markdown :global(h1) {
    font-size: 1.5em;
    letter-spacing: -0.015em;
  }
  .markdown :global(h2) {
    font-size: 1.25em;
    letter-spacing: -0.01em;
  }
  .markdown :global(a[href]) {
    color: var(--accent);
    text-decoration: underline;
    text-decoration-color: color-mix(in oklab, var(--accent) 40%, transparent);
    text-underline-offset: 2px;
  }
  .markdown :global(a[href]:hover) {
    text-decoration-color: currentColor;
  }
  /* A session's link says how the session is getting on: a dot while it is
     open, turning while it works, and a tick once it is closed out, when the
     item it stands in is crossed off. */
  .markdown :global(a[data-session]::before) {
    display: inline-block;
    box-sizing: border-box;
    width: 0.62em;
    height: 0.62em;
    margin-inline-end: 0.35em;
    border: 1.5px solid currentColor;
    border-radius: 50%;
    content: '';
  }
  .markdown :global(a[data-session][data-state='working']::before) {
    border-block-start-color: transparent;
  }
  @media (prefers-reduced-motion: no-preference) {
    .markdown :global(a[data-session][data-state='working']::before) {
      animation: session-working 1s linear infinite;
    }
  }
  @keyframes -global-session-working {
    to {
      rotate: 1turn;
    }
  }
  .markdown :global(a[data-session][data-state='blocked']) {
    color: var(--warning);
  }
  .markdown :global(a[data-session][data-state='closed']::before) {
    width: 0.38em;
    height: 0.68em;
    margin-inline: 0.12em 0.47em;
    border-width: 0 1.5px 1.5px 0;
    border-radius: 0;
    rotate: 40deg;
  }
  .markdown :global(:is(a[data-session][data-state='closed'], li[data-done])),
  .markdown :global(li[data-done] *) {
    color: var(--muted);
  }
  .markdown :global(a[data-session][data-state='closed']),
  .markdown :global(li[data-done]) {
    text-decoration: line-through;
  }
  /* STIX Two has a small x-height, so maths is scaled up to sit with the
     text, by as much as KaTeX did. A wide formula scrolls in its box instead
     of overflowing a phone. */
  .markdown :global(svg[data-markdown^='math']) {
    font-size: 1.21em;
  }
  .markdown :global(.math-display) {
    margin: 0 0 0.75em;
    overflow-x: auto;
    overflow-y: hidden;
  }
  /* Words sets a 1em margin inline. A finished reply's formula sits in the
     box above; while it streams, it has none and shrinks to fit instead. */
  .markdown :global(svg[data-markdown='math-display']) {
    max-width: 100%;
    height: auto;
    margin: 0.25em auto 0.75em !important;
  }
  .markdown :global(.math-display svg) {
    max-width: none;
    margin: 0.25em auto !important;
  }
  .markdown :global([data-markdown='mermaid']) {
    margin: 0 0 0.75em;
    overflow-x: auto;
    --pele-bg: transparent;
    --pele-fg: var(--text);
    --pele-muted: var(--muted);
    --pele-line: var(--muted);
    --pele-surface: var(--well);
    --pele-surface-alt: var(--field);
    --pele-border: color-mix(in oklab, var(--text) 22%, transparent);
  }
  .markdown :global([data-markdown='mermaid'] svg) {
    max-width: 100%;
    height: auto;
  }
  .markdown :global(code) {
    padding: 0.1em 0.35em;
    font-family: var(--mono);
    font-size: 0.85em;
    background: var(--field);
    border-radius: var(--r-xs);
  }
  /* A code block is the code block part: sunk, at its own size. */
  .markdown :global(pre) {
    padding: var(--space-4) var(--space-5);
    color: var(--code-text);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.6;
    white-space: pre-wrap;
    background: var(--well);
    border-radius: var(--r-lg);
    box-shadow: var(--sunk);
    cursor: text;
  }
  .markdown :global(pre code) {
    display: block;
    padding: 0;
    font-size: inherit;
    background: none;
  }
  .markdown :global([data-markdown='code-lines']) {
    display: block;
  }
  .markdown :global([data-markdown='code-block']) {
    position: relative;
    margin: 0 0 0.75em;
    background: var(--well);
    border-radius: var(--r-lg);
    box-shadow: var(--sunk);
  }
  .markdown :global([data-markdown='code-block'] pre) {
    margin: 0;
    background: none;
    box-shadow: none;
  }
  /* A block that names its language says so above the code, and the copy
     button joins it on hover. Plain text and diagrams keep only the button,
     floating over the corner. */
  .markdown :global([data-markdown='code-header']) {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-4);
    height: 34px;
    padding: 0 5px 0 var(--space-5);
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--canvas-scale) + 1px);
    user-select: none;
  }
  .markdown :global([data-markdown='code-header'] + pre) {
    padding-top: var(--space-1);
  }
  .markdown :global([data-language='mermaid']) {
    background: none;
  }
  .markdown
    :global(
      :is([data-language='text'], [data-language='mermaid'])
        > [data-markdown='code-header']
    ) {
    position: absolute;
    top: 5px;
    right: 5px;
    height: auto;
    padding: 0;
  }
  .markdown
    :global(
      :is([data-language='text'], [data-language='mermaid'])
        > [data-markdown='code-header']
        > span:first-child
    ) {
    display: none;
  }
  .markdown
    :global([data-language='text'] > [data-markdown='code-header'] + pre) {
    padding-top: var(--space-4);
  }
  /* Highlighted tokens carry both themes' colours (markdown.ts). */
  .markdown :global(pre span[style]) {
    color: var(--hls-light);
  }
  :global(:root[data-theme='dark']) .markdown :global(pre span[style]) {
    color: var(--hls-dark);
  }
  /* The copy action is a small ghost button. */
  .markdown :global([data-code-action]) {
    height: var(--h-sm);
    padding: 0 var(--space-4);
    color: var(--muted);
    font-family: var(--sans);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
    text-transform: lowercase;
    background: transparent;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    user-select: none;
    opacity: 0;
    transition:
      opacity var(--dur-quick) ease,
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  .markdown :global([data-markdown='code-block']:hover [data-code-action]),
  .markdown :global([data-code-action]:focus-visible) {
    opacity: 1;
  }
  .markdown :global([data-code-action]:hover) {
    color: var(--text);
    background: var(--hover);
  }
  .markdown :global(blockquote) {
    padding: 0.6em 1em;
    color: color-mix(in oklab, var(--text) 85%, var(--surface));
    background: var(--field);
    border-radius: var(--r-lg);
  }
  .markdown :global(table) {
    display: block;
    max-width: 100%;
    overflow-x: auto;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    border-collapse: collapse;
    scrollbar-width: thin;
  }
  /* scroll wide tables instead of squeezing cells,
     and wrap multi-word .prose code */
  .markdown :global(th),
  .markdown :global(td) {
    min-width: 6ch;
    padding: 4px 10px;
    overflow-wrap: normal;
    text-align: left;
    vertical-align: top;
    border: 1px solid var(--line);
  }
  .markdown :global(.prose) {
    min-width: 18ch;
  }
  .markdown :global(th),
  .markdown :global(td code) {
    white-space: nowrap;
  }
  .markdown :global(.prose code) {
    white-space: normal;
    box-decoration-break: clone;
  }
  .markdown :global(.footnotes) {
    margin-top: 1em;
    padding-top: 0.5em;
    color: var(--muted);
    font-size: 0.8125em;
    border-top: 1px solid var(--line);
  }
  .markdown :global(hr) {
    height: 1px;
    margin: 1.6em 0;
    background: var(--line);
    border: 0;
  }
</style>
