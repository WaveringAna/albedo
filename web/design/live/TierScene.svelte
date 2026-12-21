<script lang="ts">
  import TierBar from '../../src/lib/chat/TierBar.svelte';
  import type { components } from '../../src/lib/api.gen';
  import State from './State.svelte';
  import States from './States.svelte';

  type Tier = components['schemas']['Tier'];

  const tiers: Tier[] = [
    { id: 'standard', label: 'standard', detail: null },
    { id: 'fast', label: 'fast', detail: null },
    { id: 'ultrafast', label: 'ultrafast', detail: 'lowest latency' },
    { id: 'spot', label: 'spot', detail: null },
  ];

  let followed = $state<string | null>(null);
  let chosen = $state<string | null>('ultrafast');
</script>

<States>
  <State label="provider default">
    <TierBar
      {tiers}
      value={followed}
      defaultTier="standard"
      onpick={(tier) => (followed = tier)}
    />
  </State>
  <State label="chosen">
    <TierBar
      {tiers}
      value={chosen}
      defaultTier="standard"
      onpick={(tier) => (chosen = tier)}
    />
  </State>
  <State label="not offered any more">
    <TierBar {tiers} value="retired" defaultTier="standard" onpick={() => {}} />
  </State>
</States>
