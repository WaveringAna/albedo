<script lang="ts">
  import Icon from '../ui/foundation/Icon.svelte';
  import type { IconName } from '../ui/foundation/icons';

  const icons: Record<string, IconName> = {
    accounts: 'key-round',
    'extension-directory': 'plug',
    appearance: 'palette',
    layout: 'panels-top-left',
    notifications: 'bell',
    personas: 'user',
    computers: 'server',
    pairing: 'smartphone',
    connection: 'link',
  };
  let { name }: { name: string } = $props();
</script>

<Icon name={icons[name] ?? 'plug'} />
