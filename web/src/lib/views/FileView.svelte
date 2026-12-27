<script lang="ts">
  import { File, type SelectedLineRange } from '@pierre/diffs';
  import { setContext, untrack } from 'svelte';
  import { diffs } from '../sessions/anchors';
  import { ApiError, readFile, type FileText } from '../api';
  import { sessionTarget } from '../api/transport';
  import { FILE_CHANGE } from '../transcript/changeset';
  import Markdown from '../chat/Markdown.svelte';
  import { prefs } from '../ui/prefs.svelte';

  // One file as it is now, read from the session's machine and highlighted
  // by Pierre. A Markdown file can read rendered instead, its changed blocks
  // marked. Notes on its lines work as on a diff's: the file is listed for
  // anchors.ts as a diff of nothing but context lines, so quoting and finding
  // a line need nothing new.
  let {
    sessionId,
    path,
    key,
    rendered = false,
    changed = new Set<number>(),
    oncomment,
  }: {
    sessionId: string;
    path: string;
    key: string;
    rendered?: boolean;
    changed?: ReadonlySet<number>;
    oncomment?: (range: SelectedLineRange) => void;
  } = $props();

  // Rendered Markdown resolves session links outside the chat window, too.
  setContext(
    'chat-machine',
    untrack(() => sessionTarget(sessionId).machine),
  );

  let file = $state.raw<FileText | null>(null);
  let problem = $state('');
  let container = $state<HTMLElement>();
  let view = $state.raw<File>();

  $effect(() => {
    const at = path;
    const abort = new AbortController();
    file = null;
    problem = '';
    readFile(sessionId, at, abort.signal).then(
      (read) => (file = read),
      (failure) => {
        if (abort.signal.aborted) return;
        problem =
          failure instanceof ApiError && failure.code === 'file_not_text'
            ? 'not a text file'
            : failure instanceof ApiError && failure.code === 'file_too_large'
              ? 'over 1 MiB, too large to show'
              : String(failure?.message ?? failure);
      },
    );
    return () => abort.abort();
  });

  $effect(() => {
    if (!file) return;
    const lines = file.text.replace(/\n$/, '').split('\n');
    diffs.set(key, {
      path,
      change: FILE_CHANGE,
      diff: `--- a/${path}\n+++ b/${path}\n@@ -1,${lines.length} +1,${lines.length} @@\n${lines.map((line) => ` ${line}`).join('\n')}`,
    });
    return () => diffs.delete(key);
  });

  $effect(() => {
    if (!container || !file || rendered) return;
    const wrap = prefs.wrapCode;
    const shown = new File({
      theme: { dark: 'pierre-dark', light: 'pierre-light' },
      themeType: untrack(() => prefs.resolved),
      overflow: wrap ? 'wrap' : 'scroll',
      disableFileHeader: true,
      enableGutterUtility: !!oncomment,
      onGutterUtilityClick: (range) => {
        oncomment?.(range);
        setTimeout(() => shown.setSelectedLines(null));
      },
      unsafeCSS: `:host {
        --diffs-light-bg: var(--well) !important;
        --diffs-dark-bg: var(--well) !important;
        --diffs-selection-color-override: var(--accent);
        --diffs-font-family: var(--mono);
        --diffs-font-size: calc(var(--type-sm) * var(--canvas-scale));
        --diffs-line-height: 19px;
      }`,
    });
    shown.render({
      file: {
        name: path.split('/').pop() ?? path,
        contents: file.text.replace(/\n$/, ''),
      },
      containerWrapper: container,
    });
    view = shown;
    return () => {
      shown.cleanUp();
      view = undefined;
    };
  });

  $effect(() => {
    view?.setThemeType(prefs.resolved);
  });
</script>

{#if problem}
  <p class="quiet">
    <span aria-hidden="true">(｡•︿•｡)</span> couldn't open {path
      .split('/')
      .pop()}: {problem}
  </p>
{:else if !file}
  <p class="quiet">
    <span aria-hidden="true">(・ω・)ﾉ</span> opening {path.split('/').pop()}…
  </p>
{:else if rendered}
  <div class="document"><Markdown text={file.text} {changed} /></div>
{:else}
  <div class="file" data-diff={key} bind:this={container}></div>
{/if}

<style>
  .quiet {
    margin: var(--space-7) 0;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    text-align: center;
  }
  /* A code block: the file sunk in its well. */
  .file {
    overflow: hidden;
    background: var(--well);
    border-radius: var(--r-lg);
    box-shadow: var(--sunk);
  }
  .document {
    max-width: 74ch;
    padding: 4px 6px 24px;
    font-size: calc(var(--type-lg) * var(--canvas-scale));
    line-height: 1.65;
  }
  .document :global(h1) {
    font-size: calc(var(--type-3xl) * var(--canvas-scale));
    line-height: 1.15;
    letter-spacing: -0.02em;
  }
  .document :global(h2) {
    font-size: calc(var(--type-2xl) * var(--canvas-scale));
    letter-spacing: -0.01em;
  }
  .document :global(h3) {
    font-size: calc(var(--type-xl) * var(--canvas-scale));
  }
  /* A block this checkout changed: tinted, with a bar in the margin. */
  .document :global(.block.changed) {
    position: relative;
    margin: 0 -12px 2px;
    padding: 2px 12px 1px;
    background: color-mix(in oklab, var(--diff-add) 60%, transparent);
    border-radius: var(--r-md);
  }
  .document :global(.block.changed)::before {
    position: absolute;
    top: 6px;
    bottom: 6px;
    left: 0;
    width: 3px;
    background: var(--success);
    border-radius: 2px;
    content: '';
  }
</style>
