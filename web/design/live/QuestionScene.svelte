<!-- The questions albedo waits on, docked as they are above a chat's composer. -->
<script lang="ts">
  import QuestionDock from '../../src/lib/chat/QuestionDock.svelte';
  import { SessionQuestions } from '../../src/lib/runtime/questions.svelte';

  let { session = 'fields' }: { session?: string } = $props();

  // svelte-ignore state_referenced_locally (the scene shows one session)
  const questions = new SessionQuestions(session);
  questions.setEnabled(true);
  void questions.refresh();
  $effect(() => () => questions.destroy());
</script>

<div class="window"><QuestionDock {questions} /></div>

<style>
  .window {
    display: grid;
    width: min(560px, 100%);
    padding: var(--space-5);
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
  }
</style>
