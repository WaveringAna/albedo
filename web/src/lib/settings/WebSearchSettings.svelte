<script lang="ts">
  import RankedProviders from './RankedProviders.svelte';
  import SettingsEmpty from './SettingsEmpty.svelte';
  import SettingsPane from './SettingsPane.svelte';
  import { changeWebSearchProvider, listWebSearchProviders } from '../api';

  // The /web-search page. The top provider that is on searches; each one below
  // is called only when every one above fails or finds nothing.
  let {
    active = true,
    onopen,
  }: {
    active?: boolean;
    onopen?: (section: 'extensions' | 'configuration') => void;
  } = $props();
</script>

<SettingsPane>
  <RankedProviders
    {active}
    label="Web search providers, in the order they are tried"
    alloff="Every provider is off, so web searches fail until one is turned on."
    read={listWebSearchProviders}
    write={changeWebSearchProvider}
  >
    {#snippet missing()}<SettingsEmpty
        title="web search is off"
        description="Turn on the web-search extension to choose its providers."
        action="open extensions"
        onclick={onopen && (() => onopen('extensions'))}
      />{/snippet}
    {#snippet empty()}<SettingsEmpty
        title="no search providers available"
        description="Enable a search provider’s extension (Claude, ChatGPT, Gemini, Perplexity or Exa)."
        action="open extensions"
        onclick={onopen && (() => onopen('extensions'))}
      />{/snippet}
  </RankedProviders>
  <p class="hint">
    Use <kbd>Alt</kbd>+<kbd>↑</kbd> or <kbd>Alt</kbd>+<kbd>↓</kbd> to reorder.
    Choose search models in {#if onopen}<button
        class="link"
        onclick={() => onopen('configuration')}
      >
        extension settings
      </button>{:else}extension settings{/if}.
  </p>
</SettingsPane>

<style>
  p {
    margin: 0;
  }
  .hint {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.5;
  }
  .link {
    padding: 0;
    color: var(--accent);
    font: inherit;
    text-decoration: underline;
    text-decoration-color: color-mix(in oklab, var(--accent) 40%, transparent);
    text-underline-offset: 2px;
    background: none;
    border: 0;
    cursor: pointer;
  }
</style>
