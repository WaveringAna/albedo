<!-- Where a session's transcript matched a search: up to two lines, the match marked. -->
<script lang="ts">
  import { excerpt } from './sessions/search-match';

  let { match, query }: { match: string; query: string } = $props();
</script>

<span class="match">
  {#each excerpt(match, query) as segment}{#if segment.hit}<mark>
        {segment.text}
      </mark>{:else}{segment.text}{/if}{/each}
</span>

<style>
  .match {
    display: -webkit-box;
    min-width: 0;
    overflow: hidden;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.4;
    overflow-wrap: anywhere;
    -webkit-line-clamp: 2;
    line-clamp: 2;
    -webkit-box-orient: vertical;
  }
  mark {
    padding: 0;
    color: var(--text);
    font-weight: var(--weight-strong);
    background: none;
  }
</style>
