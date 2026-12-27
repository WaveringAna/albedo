<script lang="ts">
  import { untrack, type ComponentProps } from 'svelte';
  import { draftOf } from '../chat/drafts';
  import { layout } from '../ui/layout.svelte';
  import Chat from '../chat/Chat.svelte';
  import { mesh } from './mesh.svelte';
  import SavedChat from './SavedChat.svelte';

  let props: ComponentProps<typeof Chat> = $props();
  const blocked = $derived(mesh.blocked(props.sessionId));
  // Keep outstanding sends, held messages and edits with the original Chat.
  // A session first opened offline has no live state to preserve.
  let opened = $state(false);
  $effect(() => {
    if (!blocked) {
      opened = true;
      return;
    }
    if (!props.inline) return;
    const reply = layout.takeReply(
      props.sessionId,
      props.full ? 'focus' : 'phone',
    );
    if (reply)
      untrack(() =>
        draftOf(reply.session).restore([
          { text: reply.text, images: [], files: [] },
        ]),
      );
  });
</script>

{#if opened || !blocked}
  <div class="live" hidden={blocked} inert={blocked}>
    <Chat {...props} />
  </div>
{/if}
{#if blocked}
  <SavedChat sessionId={props.sessionId} onback={props.onback} />
{/if}

<style>
  .live:not([hidden]) {
    display: contents;
  }
</style>
