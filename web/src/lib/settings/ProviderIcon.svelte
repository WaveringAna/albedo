<script lang="ts" module>
  import DOMPurify from 'dompurify';

  // Brand marks from Lobe Icons (MIT; icons/SOURCES.md), monochrome in
  // currentColor so they follow the theme. Bundled at build time and still
  // sanitised: a file is markup, and markup only reaches the page clean.
  const files = import.meta.glob('./icons/*.svg', {
    query: '?raw',
    import: 'default',
    eager: true,
  }) as Record<string, string>;
  const icons = new Map(
    Object.entries(files).map(([path, svg]) => [
      path.replace(/^\.\/icons\/|\.svg$/g, ''),
      DOMPurify.sanitize(svg, {
        USE_PROFILES: { svg: true },
        FORBID_TAGS: ['style', 'foreignObject'],
        FORBID_ATTR: ['style'],
        RETURN_DOM_FRAGMENT: true,
      }),
    ]),
  );

  /** Puts a copy of a cleaned mark in the element: nodes, never an HTML string. */
  function mark(node: HTMLElement, fragment: DocumentFragment) {
    node.replaceChildren(fragment.cloneNode(true));
    return {
      update: (next: DocumentFragment) =>
        node.replaceChildren(next.cloneNode(true)),
    };
  }

  // Which mark an extension, connect option or endpoint gets. The generic
  // OpenAI-compatible extension takes its mark from where it sends.
  const byExtension: Record<string, string> = {
    nexus: 'compatible',
    'opencode-go': 'opencode',
    'opencode-zen': 'opencode',
    openai: 'compatible',
    'anthropic-api': 'claude',
    'google-ai-studio': 'antigravity',
  };
  const byOption: Record<string, string> = {
    anthropic: 'claude',
    'opencode-go-key': 'opencode',
    'opencode-zen': 'opencode',
    'mistral-key': 'mistral',
    openai: 'compatible',
    agy: 'antigravity',
    acp: 'acp',
  };
  const byFlavor: Record<string, string> = {
    antigravity: 'antigravity',
    omp: 'omp',
  };
  const byHost: [RegExp, string][] = [
    [/openrouter\.ai$/, 'openrouter'],
    [/ollama\.com$/, 'ollama'],
    [/aliyuncs\.com$/, 'alibaba'],
    [/(^|\.)openai\.com$/, 'codex'],
    [/mistral\.ai$/, 'mistral'],
    [/perplexity\.ai$/, 'perplexity'],
  ];

  /** Whether a brand mark is bundled under this name. */
  export function hasMark(name: string): boolean {
    return icons.has(name);
  }

  export function iconFor(key: {
    extension?: string;
    option?: string;
    endpoint?: string | null;
    flavor?: string | null;
  }): string {
    if (key.flavor && Object.hasOwn(byFlavor, key.flavor))
      return byFlavor[key.flavor];
    if (key.option !== undefined && Object.hasOwn(byOption, key.option))
      return byOption[key.option];
    if (key.option?.startsWith('login:')) {
      const id = key.option.slice(6);
      return Object.hasOwn(byExtension, id) ? byExtension[id] : id;
    }
    if (key.option && icons.has(key.option)) return key.option;
    if (key.endpoint) {
      try {
        const host = new URL(key.endpoint).host;
        const found = byHost.find(([pattern]) => pattern.test(host));
        if (found) return found[1];
      } catch {
        /* not a URL: fall through */
      }
    }
    if (key.extension)
      return Object.hasOwn(byExtension, key.extension)
        ? byExtension[key.extension]
        : key.extension;
    return '';
  }
</script>

<script lang="ts">
  let {
    name,
    label,
    size = 20,
    bare = false,
  }: { name: string; label: string; size?: number; bare?: boolean } = $props();
  const svg = $derived(icons.get(name));
  // The initial stands in for a mark at about two thirds of its size, on the type scale.
  const initialType = $derived(
    size <= 14
      ? '2xs'
      : size <= 16
        ? 'xs'
        : size <= 18
          ? 'sm'
          : size <= 20
            ? 'md'
            : 'lg',
  );
</script>

<span class="brand" class:bare style:--size={`${size}px`} aria-hidden="true">
  {#if svg}<span class="mark" use:mark={svg}></span>{:else}<span
      class="initial"
      style:font-size={`calc(var(--type-${initialType}) * var(--ui-scale))`}
    >
      {label.trim().charAt(0).toUpperCase()}
    </span>{/if}
</span>

<style>
  .brand {
    display: inline-grid;
    flex: none;
    place-items: center;
    width: calc(var(--size) + 10px);
    height: calc(var(--size) + 10px);
    color: var(--text);
    background: var(--field);
    border-radius: var(--r-md);
  }
  .brand.bare {
    width: var(--size);
    height: var(--size);
    border-radius: 0;
    background: none;
    color: inherit;
  }
  .mark {
    display: contents;
  }
  .brand :global(svg) {
    width: var(--size);
    height: var(--size);
    display: block;
  }
  .initial {
    font-weight: var(--weight-strong);
    color: var(--muted);
  }
</style>
