<script lang="ts">
  import ChoiceCards from '../../src/lib/ui/parts/ChoiceCards.svelte';

  let keep = $state('summary');
</script>

<div>
  <ChoiceCards
    label="what the copy keeps"
    bind:value={keep}
    options={[
      {
        value: 'summary',
        label: 'a summary',
        desc: 'albedo starts from what was decided.',
        icons: [{ name: 'text' }],
      },
      {
        value: 'all',
        label: 'the whole chat',
        desc: 'every message, so nothing has to be said again.',
        icons: [{ name: 'text' }, { name: 'message-square', lead: true }],
      },
      {
        value: 'files',
        label: 'chat and files',
        desc: 'this session has no files.',
        disabled: true,
      },
    ]}
  />
</div>

<style>
  div {
    width: min(620px, 100%);
  }
</style>
