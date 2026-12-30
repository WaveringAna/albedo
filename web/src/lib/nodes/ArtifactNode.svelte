<script lang="ts">
  import ArtifactTab from '../ArtifactTab.svelte';
  import { artifacts } from '../runtime/artifacts.svelte';
  import type { ArtifactWindow, WindowProps } from '../board/board.svelte';
  import { windowBoard } from '../board/boards.svelte';
  import { mesh } from '../pairing/mesh.svelte';
  import { ago } from '../ui/format';
  import MenuButton from '../MenuButton.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Badge from '../ui/parts/Badge.svelte';
  import ArtifactView from '../views/ArtifactView.svelte';
  import WindowFrame from './WindowFrame.svelte';

  // A page the agent made, beside the chat it came from. It follows the
  // newest version unless pinned to one from the version menu.
  let { id, data, selected }: WindowProps<ArtifactWindow> = $props();
  const getBoard = windowBoard();
  const detail = $derived(artifacts.get(data.artifact));
  const title = $derived(
    mesh.title(data.artifact, detail?.title ?? 'artifact'),
  );
  const shown = $derived(data.version ?? detail?.version);
  let reloads = $state(0);
  let failures = $state<string[]>([]);
  let listed = $state(false);

  /** Follows the newest version, or pins `version`. */
  function pin(version: number | null) {
    listed = false;
    getBoard()?.pinArtifact(id, version);
  }
</script>

<WindowFrame {id} selected={!!selected} {title}>
  {#snippet meta()}
    {#if failures.length}
      <span class="failed" title={failures.join('\n')}>
        <Badge tone="danger" dot>
          {failures.length === 1 ? 'an error' : `${failures.length} errors`}
        </Badge>
      </span>
    {/if}
    {#if detail && shown}
      <span class="page nodrag">
        <MenuButton
          label={data.version === null
            ? 'version: following the newest'
            : 'version: pinned'}
          bind:open={listed}
        >
          {#snippet icon()}
            v{shown}{#if detail.versions > 1 && data.version !== null}<span
                class="how"
              >
                pinned
              </span>{/if}
          {/snippet}
          <li>
            <button class:on={data.version === null} onclick={() => pin(null)}>
              <span>follow the newest</span><span class="when">
                v{detail.version}
              </span><Icon name="check" class="check" />
            </button>
          </li>
          {#each detail.history as item (item.version)}
            <li>
              <button
                class:on={data.version === item.version}
                onclick={() => pin(item.version)}
              >
                <span>v{item.version}</span><span class="when">
                  {ago(new Date(item.created_at).toISOString())}
                </span><Icon name="check" class="check" />
              </button>
            </li>
          {/each}
        </MenuButton>
        <ArtifactTab artifact={detail} pinned={data.version} />
      </span>
    {/if}
  {/snippet}

  {#snippet menu()}
    <button class="item" role="menuitem" onclick={() => reloads++}>
      <Icon name="refresh-cw" />reload the page
    </button>
  {/snippet}

  <ArtifactView
    windowId={id}
    zoom={getBoard()?.zoomOf(id) ?? 1}
    artifactId={data.artifact}
    sessionId={data.sessionId}
    latest={data.latest}
    version={data.version}
    {reloads}
    onfailures={(found) => (failures = found)}
  />
</WindowFrame>

<style>
  .failed {
    display: inline-flex;
  }
  .page {
    display: inline-flex;
    align-items: center;
    gap: var(--space-1);
  }
  .how {
    margin-inline-start: var(--space-2);
    color: var(--muted);
    font-weight: var(--weight-regular);
  }
  .page :global(.check) {
    align-self: center;
    visibility: hidden;
    color: var(--accent);
  }
  .on :global(.check) {
    visibility: visible;
  }
</style>
