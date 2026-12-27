<script lang="ts">
  import type { Session } from '../api';
  import Icon from '../ui/foundation/Icon.svelte';
  import { sessions } from './sessions.svelte';

  let { session, close }: { session?: Session; close?: () => void } = $props();
  let saving = $state(false);
  let problem = $state('');

  async function toggle(field: 'pinned' | 'archived') {
    if (!session || saving) return;
    const { id, preferences } = session;
    saving = true;
    const error = await sessions.mark(id, { [field]: !preferences[field] });
    saving = false;
    if (session?.id !== id) return;
    problem = error ?? '';
    if (!problem) close?.();
  }
</script>

{#snippet action(field: 'pinned' | 'archived', label: string)}
  {#if close}
    <li>
      <button disabled={saving} onclick={() => toggle(field)}>{label}</button>
    </li>
  {:else}
    <button class="item" role="menuitem" onclick={() => toggle(field)}>
      <Icon name={field === 'pinned' ? 'pin' : 'archive'} />{label}
    </button>
  {/if}
{/snippet}

{#if session}
  {#if !session.preferences.archived}
    {@render action('pinned', session.preferences.pinned ? 'unpin' : 'pin')}
  {/if}
  {@render action(
    'archived',
    session.preferences.archived ? 'unarchive' : 'archive',
  )}
  {#if close && problem}<li role="alert">{problem}</li>{/if}
{/if}
