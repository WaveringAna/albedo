<!-- The composer with its place line, and the dialog a picked computer opens. -->
<script lang="ts">
  import type { GitCopies } from '../../src/lib/api';
  import Composer from '../../src/lib/chat/Composer.svelte';
  import ContextChip from '../../src/lib/chat/ContextChip.svelte';
  import { Draft } from '../../src/lib/chat/drafts';
  import ModelPicker from '../../src/lib/chat/ModelPicker.svelte';
  import MoveDialog from '../../src/lib/chat/move/MoveDialog.svelte';
  import {
    SessionMove,
    type Destination,
  } from '../../src/lib/chat/move/move.svelte';
  import PlaceLine from '../../src/lib/chat/PlaceLine.svelte';
  import { sessions } from '../fixtures/data';

  const session = sessions.find((item) => item.id === 'design')!;
  const draft = new Draft();
  let move = $state.raw<SessionMove | null>(null);

  function pick(to: Destination, copies: Promise<GitCopies>) {
    move = new SessionMove(session.id, to, copies, session.name);
  }
  function close() {
    move?.close();
    move = null;
  }
</script>

{#snippet tools()}
  <ContextChip {session} usage={session.usage} />
  <ModelPicker {session} />
{/snippet}

<div class="window">
  <PlaceLine {session} running={false} onpick={pick} />
  <Composer {draft} busy={false} {tools} onsend={() => {}} />
</div>
{#if move}
  <MoveDialog {move} running={false} from="desk" onclose={close} />
{/if}

<style>
  .window {
    width: min(640px, 100%);
    padding: var(--space-5);
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
  }
</style>
