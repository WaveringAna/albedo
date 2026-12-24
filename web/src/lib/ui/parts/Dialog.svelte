<!--
  The dialog: a modal over a dimmed board, open while it is mounted. A header
  (its h2 and first line), an optional body and a footer of buttons, 24px in
  from every edge. Esc calls `oncancel`; a press on the scrim does too when
  `dismissible`. When it goes away the focus goes back to what had it. With
  `sheet` it sits at the bottom of a phone with buttons the full width; with
  `fullscreen` it takes a phone's whole screen.
-->
<script lang="ts">
  import { onMount, type Snippet } from 'svelte';
  import type { HTMLDialogAttributes } from 'svelte/elements';

  type Props = Omit<HTMLDialogAttributes, 'oncancel'> & {
    /** Esc, or a press on the scrim when `dismissible`. */
    oncancel: () => void;
    dismissible?: boolean;
    /** The width it takes up to, where the screen has room. */
    width?: string;
    /** A selector for what takes the focus when it opens; otherwise `autofocus` or the first control. */
    focus?: string;
    sheet?: boolean;
    fullscreen?: boolean;
    element?: HTMLDialogElement;
    header: Snippet;
    children?: Snippet;
    footer?: Snippet;
  };
  let {
    oncancel,
    dismissible = false,
    width = '440px',
    focus,
    sheet = false,
    fullscreen = false,
    element = $bindable(),
    header,
    children,
    footer,
    class: className = '',
    ...rest
  }: Props = $props();

  onMount(() => {
    const before = document.activeElement;
    element?.showModal();
    if (focus) element?.querySelector<HTMLElement>(focus)?.focus();
    return () => {
      if (before instanceof HTMLElement && before.isConnected) before.focus();
    };
  });
</script>

<dialog
  {...rest}
  bind:this={element}
  class="dialog {className}"
  class:sheet
  class:fullscreen
  style:--dialog-width={width}
  oncancel={(event) => (event.preventDefault(), oncancel())}
  onclick={(event) => {
    if (dismissible && event.target === element) oncancel();
    rest.onclick?.(event);
  }}
>
  <header>{@render header()}</header>
  {#if children}<div class="body">{@render children()}</div>{/if}
  {#if footer}<footer>{@render footer()}</footer>{/if}
</dialog>

<style>
  .dialog {
    width: min(var(--dialog-width), calc(100vw - 32px));
    max-height: calc(100dvh - 32px);
    padding: 0;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale));
    background: var(--raised);
    border: 0;
    border-radius: var(--r-xl);
    box-shadow: var(--overlay);
    overflow-wrap: anywhere;
  }
  .dialog[open] {
    animation: dialog-in var(--dur-slow) var(--ease-out);
  }
  .dialog::backdrop {
    background: var(--scrim);
    backdrop-filter: blur(2px);
  }
  .dialog[open]::backdrop {
    animation: fade-in var(--dur-slow) ease;
  }
  @keyframes dialog-in {
    from {
      opacity: 0;
      transform: translateY(6px) scale(0.97);
    }
  }
  @keyframes fade-in {
    from {
      opacity: 0;
    }
  }
  header {
    display: grid;
    gap: var(--space-2);
    padding: var(--space-7) var(--space-7) 0;
  }
  header :global(h2) {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    margin: 0;
    font-size: calc(var(--type-xl) * var(--ui-scale));
  }
  header :global(p) {
    margin: 0;
    color: var(--muted);
    text-wrap: pretty;
  }
  .body {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    gap: var(--space-4);
    padding: var(--space-6) var(--space-7);
    overflow: auto;
  }
  footer {
    display: flex;
    justify-content: flex-end;
    gap: var(--space-4);
    padding: 0 var(--space-7) var(--space-7);
  }
  header + footer {
    padding-top: var(--space-7);
  }
  @media (prefers-reduced-motion: reduce) {
    @keyframes dialog-in {
      from {
        opacity: 0;
      }
    }
  }
  @media (max-width: 760px) {
    .sheet {
      width: calc(100vw - 32px);
      margin: auto auto 16px;
    }
    .sheet footer :global(kbd) {
      display: none;
    }
    .sheet footer > :global(*) {
      flex: 1;
    }
    .fullscreen {
      inset: 0;
      width: 100vw;
      max-width: none;
      height: 100dvh;
      max-height: 100dvh;
      margin: 0;
      border-radius: 0;
    }
  }
</style>
