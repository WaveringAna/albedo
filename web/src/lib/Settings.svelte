<script lang="ts">
  import { paired } from './pairing/mode';
  import { onMount } from 'svelte';
  import {
    extensionChoices,
    type ExtensionChoices,
    listGlobalExtensions,
    readAuth,
    type Auth,
    type DeclaredSettings,
    readSettingsGroup,
  } from './api';
  import { settingsPanes, type Destination } from './settings/panes';
  import SettingsEmpty from './settings/SettingsEmpty.svelte';
  import SettingsHeading from './settings/SettingsHeading.svelte';
  import SettingsIcon from './settings/SettingsIcon.svelte';
  import ExtensionIcon from './settings/ExtensionIcon.svelte';
  import ExtensionSwitch from './settings/ExtensionSwitch.svelte';
  import { forgetPairing } from './pairing/pairing-key';
  import ComputersSettings from './settings/ComputersSettings.svelte';
  import PairingSettings from './settings/PairingSettings.svelte';
  import BrowserSettings from './settings/BrowserSettings.svelte';
  import AccountsSettings from './settings/AccountsSettings.svelte';
  import ConfigurationSettings from './settings/ConfigurationSettings.svelte';
  import ToolSignIns from './settings/ToolSignIns.svelte';
  import { mcp } from './settings/mcp.svelte';
  import { settingsNav } from './settings/settingsNav.svelte';
  import ExtensionsView from './views/ExtensionsView.svelte';
  import PersonasSettings from './settings/PersonasSettings.svelte';
  import PersonaSessionSwitch from './settings/PersonaSessionSwitch.svelte';
  import { sessions } from './sessions/sessions.svelte';
  import Badge from './ui/parts/Badge.svelte';
  import Button from './ui/parts/Button.svelte';
  import Field from './ui/parts/Field.svelte';
  import InputGroup from './ui/parts/InputGroup.svelte';
  import Select from './ui/parts/Select.svelte';
  import Sidebar from './ui/parts/Sidebar.svelte';
  import Icon from './ui/foundation/Icon.svelte';

  let {
    onclose,
    showHeader = false,
    boardId = null,
  }: {
    onclose: () => void;
    showHeader?: boolean;
    boardId?: string | null;
  } = $props();
  let confirmDisconnect = $state(false);
  let disconnectError = $state(false);
  async function disconnectBrowser() {
    disconnectError = false;
    try {
      await forgetPairing();
    } catch {
      disconnectError = true;
    }
  }
  let auth = $state.raw<Auth | null>(null);
  let available = $state.raw<Destination[]>([]);
  // An inventory refresh can remove a service while its form is being edited.
  let editingMcp = $state.raw<Destination>();
  const contributed = $derived(
    editingMcp && mcp.formDirty && !available.some((p) => p.id === 'mcp')
      ? [...available, editingMcp]
      : available,
  );
  let choices = $state.raw<ExtensionChoices | null>(null);
  let inventoryReady = $state(false);
  let inventoryError = $state('');
  let read: AbortController | undefined;
  async function refreshPanes() {
    read?.abort();
    const request = new AbortController();
    read = request;
    try {
      const [inventory, settings, accountResult, choiceResult] =
        await Promise.all([
          listGlobalExtensions(request.signal),
          readSettingsGroup<DeclaredSettings>(
            'extension_settings',
            request.signal,
          ),
          readAuth(request.signal).then(
            (value) => ({ value, error: '' }),
            (error) => ({ value: null, error: String(error) }),
          ),
          // The enabled switches; a failure only hides them.
          extensionChoices(undefined, request.signal).catch(() => null),
        ]);
      if (!request.signal.aborted) {
        editingMcp = contributed.find((p) => p.id === 'mcp');
        if (accountResult.value) auth = accountResult.value;
        choices = choiceResult;
        available = settingsPanes(inventory, settings.value.sections, auth);
        inventoryError = accountResult.error
          ? 'Couldn’t refresh tool accounts.'
          : '';
      }
    } catch (error) {
      if (!request.signal.aborted)
        inventoryError = 'Couldn’t load extensions. ' + String(error);
    } finally {
      if (!request.signal.aborted) inventoryReady = true;
    }
  }
  onMount(() => {
    void refreshPanes();
    window.addEventListener('focus', refreshPanes);
    return () => {
      read?.abort();
      window.removeEventListener('focus', refreshPanes);
    };
  });

  const groups = [
    {
      label: 'connections',
      scope: 'shared daemon',
      sections: [
        {
          id: 'accounts',
          label: 'providers',
          description: 'Subscriptions, API keys, and account rotation.',
        },
        {
          id: 'computers',
          label: 'computers',
          description: 'Link your computers and see their sessions together.',
        },
        {
          id: 'pairing',
          label: 'pairing',
          description:
            'Invite apps to connect to this computer or remove a pairing.',
        },
      ],
    },
    {
      label: 'agent',
      scope: 'shared daemon',
      sections: [
        { id: 'extension-directory', label: 'extensions', description: '' },
        {
          id: 'personas',
          label: 'personas',
          description: 'Reusable instructions for new sessions.',
        },
      ],
    },
    {
      label: 'preferences',
      scope: 'this browser',
      sections: [
        {
          id: 'appearance',
          label: 'appearance',
          description:
            'Choose this browser’s theme, colours, and fonts. Below, set the shared daemon’s assistant name, live output, and Prometheus metrics when available.',
        },
        {
          id: 'layout',
          label: 'layout',
          description:
            'Choose how sessions and the canvas are arranged in this browser.',
        },
        {
          id: 'notifications',
          label: 'notifications',
          description: 'Control desktop alerts for sessions and agent mail.',
        },
        ...(paired
          ? [
              {
                id: 'connection',
                label: 'connection',
                description:
                  'This browser connects to Albedo running on your computer.',
              },
            ]
          : []),
      ],
    },
  ];
  const extensionTools = [
    { id: 'extensions', label: 'manage extensions', description: '' },
    { id: 'configuration', label: 'all settings', description: '' },
  ];
  let query = $state('');
  const matches = $derived(
    contributed.filter((pane) =>
      (pane.label + ' ' + pane.owner)
        .toLowerCase()
        .includes(query.trim().toLowerCase()),
    ),
  );
  const firstSection = 'accounts';
  let selected = $state(firstSection);
  let visited = $state<string[]>([firstSection]);
  let content = $state<HTMLElement>();
  let configurationSaving = $state(false);
  let extensionsSaving = $state(false);
  let switchSaving = $state(false);
  /** The session whose own extension choices the extensions tab shows too; none shows the global defaults alone. */
  let extensionsSession = $state('');
  let personaSession = $state('');
  let personaCatalogGeneration = $state(0);
  const personaPickedSession = $derived(sessions.byId.get(personaSession));
  const pickedSession = $derived(
    sessions.byId.has(extensionsSession) ? extensionsSession : undefined,
  );
  const saving = $derived(
    configurationSaving || extensionsSaving || switchSaving,
  );
  let configurationDirty = $state(false);
  let confirming = $state(false);
  let confirmation = $state<HTMLElement>();
  const extension = $derived(contributed.find((pane) => pane.id === selected));
  const showFields = $derived(
    selected === 'configuration' || !!extension?.hasFields,
  );
  // Keep one editor across panes so its drafts and ETag travel together.
  let editorOpened = $state(false);
  $effect(() => {
    if (showFields) editorOpened = true;
  });
  const navId = $derived(
    extension || extensionTools.some((p) => p.id === selected)
      ? 'extension-directory'
      : selected,
  );
  const group = $derived(
    groups.find((g) => g.sections.some((s) => s.id === navId)) ?? groups[0],
  );
  const current = $derived(
    extension ??
      extensionTools.find((p) => p.id === selected) ??
      group.sections.find((s) => s.id === selected) ??
      group.sections[0],
  );
  const paneFor = (owner: string) =>
    contributed.find((pane) => pane.owner === owner);
  const dirty = $derived(configurationDirty);

  function configureExtension(owner: string) {
    const pane = paneFor(owner);
    return pane ? () => choose(pane.id) : undefined;
  }

  function choose(id: string) {
    selected = id;
    if (!visited.includes(id)) visited = [...visited, id];
    confirming = false;
    content?.scrollTo({ top: 0 });
  }

  // Another surface (the palette) can ask to open Settings on a section.
  // Only the target board's settings window (or the phone dialog) consumes it.
  $effect(() => {
    const request = settingsNav.request;
    if (!request || request.board !== boardId) return;
    const target = [
      ...groups.flatMap((g) => g.sections),
      ...extensionTools,
      ...contributed,
    ].find((s) => s.id === request.section);
    if (!target && !inventoryReady) return;
    choose(target?.id ?? 'extension-directory');
    settingsNav.request = null;
  });

  $effect(() => {
    if (current.id !== selected) choose('extension-directory');
  });

  export function canClose(): boolean {
    if (saving) return false;
    if (dirty || mcp.formDirty) {
      confirming = true;
      content?.scrollTo({ top: 0 });
      return false;
    }
    return true;
  }

  export function requestClose() {
    if (canClose()) onclose();
  }

  $effect(() => {
    if (confirming) confirmation?.querySelector<HTMLElement>('button')?.focus();
  });

  // Editing a field or using section controls must not run canvas shortcuts.
  function keydown(event: KeyboardEvent) {
    if (event.ctrlKey || event.metaKey) return;
    if (event.key === 'Escape' && !confirming) return;
    event.stopPropagation();
    if (event.key === 'Escape') confirming = false;
  }
</script>

{#snippet sessionPicker()}
  <div class="session-pick">
    <Field label="session">
      {#snippet control({ id })}
        <Select {id} bind:value={extensionsSession} disabled={extensionsSaving}>
          <option value="">none</option>
          {#each sessions.list as session (session.id)}<option
              value={session.id}
            >
              {session.name || 'untitled session'}
            </option>{/each}
        </Select>
      {/snippet}
    </Field>
  </div>
{/snippet}

<!-- svelte-ignore a11y_no_noninteractive_element_interactions (only prevents canvas shortcuts while editing) -->
<section class="settings" aria-label="Settings" onkeydown={keydown}>
  <div class="page" class:with-header={showHeader}>
    {#if showHeader}<header>
        <div class="identity">
          <span class="spark" aria-hidden="true">✦</span>
          <h1 id="settings-title">settings</h1>
        </div>
        {#if saving}<span class="saving" role="status">
            saving settings…
          </span>{/if}
        <Button
          variant="ghost"
          icon="x"
          label="Close settings"
          title="Close settings (Esc)"
          disabled={saving}
          onclick={requestClose}
        />
      </header>{/if}
    <div class="rail nowheel holds-wheel">
      <Sidebar name="settings" label="Settings" width={200}>
        {#snippet children({ folded })}
          <nav aria-label="Settings sections">
            {#each groups as group (group.label)}
              <div class="nav-group" role="group" aria-label={group.label}>
                {#each group.sections as section (section.id)}
                  <button
                    aria-current={navId === section.id ? 'page' : undefined}
                    aria-label={folded ? section.label : undefined}
                    title={folded ? section.label : undefined}
                    onclick={() => choose(section.id)}
                  >
                    <SettingsIcon name={section.id} />
                    <span class="fold-hide">{section.label}</span>
                    {#if section.id === 'extension-directory' && configurationDirty}<span
                        class="draft"
                        aria-label="unsaved changes"
                      >
                        ●
                      </span>{/if}
                  </button>
                {/each}
              </div>
            {/each}
          </nav>
        {/snippet}
      </Sidebar>
    </div>
    <div class="picker">
      <Select
        aria-label="settings section"
        value={navId}
        onchange={(event) => choose(event.currentTarget.value)}
      >
        {#each groups as group (group.label)}
          <optgroup label={group.label}>
            {#each group.sections as section (section.id)}
              <option value={section.id}>
                {section.label}{section.id === 'extension-directory' &&
                configurationDirty
                  ? ' · unsaved changes'
                  : ''}
              </option>
            {/each}
          </optgroup>
        {/each}
      </Select>
    </div>
    <div
      class="content nowheel"
      class:fill={selected === 'extensions'}
      bind:this={content}
    >
      {#if navId === 'extension-directory' && selected !== navId}
        <Button
          class="back"
          variant="ghost"
          size="sm"
          icon="chevron-left"
          onclick={() => choose('extension-directory')}
        >
          extensions
        </Button>
      {/if}
      <SettingsHeading
        title={current.label}
        scope={selected === 'appearance' ? 'browser + daemon' : group.scope}
        description={extension ? undefined : current.description}
      />
      {#if extension?.owner && choices}<ExtensionSwitch
          owner={extension.owner}
          {choices}
          onchange={refreshPanes}
          onbusy={(value) => (switchSaving = value)}
        />{/if}
      {#if inventoryError}<p class="inventory-error" role="status">
          {inventoryError}
          <Button size="sm" onclick={refreshPanes}>retry</Button>
        </p>{/if}
      {#if confirming}
        <div class="confirmation" role="alert" bind:this={confirmation}>
          <Icon name="triangle-alert" />
          <strong>leave unsaved changes behind?</strong>
          <p>
            Your unsaved edits will be lost. Browser preferences are already
            kept.
          </p>
          <div class="confirmation-actions">
            <Button onclick={() => (confirming = false)}>keep editing</Button>
            <Button variant="danger" solid onclick={onclose}>
              discard changes and close
            </Button>
          </div>
        </div>
      {/if}
      {#if selected === 'appearance' || selected === 'layout' || selected === 'notifications'}
        <BrowserSettings section={selected} />
      {/if}
      {#if selected === 'connection'}
        <p class="connection-note">
          Forgetting this pairing makes this browser delete its key, so it stops
          connecting. The computer running Albedo keeps this browser on its list
          until you remove it there, under
          <strong>pairing</strong>.
        </p>
        <div class="connection-actions">
          {#if confirmDisconnect}
            <Button variant="danger" solid onclick={disconnectBrowser}>
              forget pairing
            </Button>
            <Button variant="ghost" onclick={() => (confirmDisconnect = false)}>
              cancel
            </Button>
          {:else}
            <Button variant="danger" onclick={() => (confirmDisconnect = true)}>
              forget this pairing
            </Button>
          {/if}
        </div>
        {#if disconnectError}<p class="error" role="alert">
            Couldn’t forget this browser’s pairing.
          </p>{/if}
      {/if}
      {#if selected === 'computers'}
        <ComputersSettings />
      {/if}
      {#if selected === 'pairing'}
        <PairingSettings />
      {/if}
      {#if selected === 'extension-directory'}
        <div class="directory">
          <div class="toolbar">
            {#if contributed.length}
              <InputGroup class="find">
                <Icon name="search" />
                <input
                  type="search"
                  aria-label="find an extension"
                  placeholder="find an extension"
                  bind:value={query}
                />
              </InputGroup>
            {/if}
            {#each extensionTools as action (action.id)}
              <Button onclick={() => choose(action.id)}>{action.label}</Button>
            {/each}
          </div>
          <div class="destinations">
            {#each matches as pane (pane.id)}
              <button class:off={pane.off} onclick={() => choose(pane.id)}>
                <span class="ext-icon">
                  <ExtensionIcon owner={pane.owner ?? ''} label={pane.label} />
                </span>
                <span class="label">{pane.label}</span>
                {#if pane.off}<Badge>off</Badge>{/if}
                <Icon name="chevron-right" class="chevron" />
              </button>
            {:else}
              {#if query}<p class="quiet">
                  No matching extensions.
                </p>{:else if !inventoryReady}<p class="quiet">Loading…</p>{/if}
            {/each}
          </div>
        </div>
      {/if}
      {#if visited.includes('extensions')}
        <section
          class="fill"
          hidden={selected !== 'extensions'}
          aria-label="Extension selection"
        >
          <ExtensionsView
            sessionId={pickedSession}
            onbusy={(value) => (extensionsSaving = value)}
            ondefaults={refreshPanes}
            configure={configureExtension}
            below={sessionPicker}
          />
        </section>
      {/if}
      {#if visited.includes('personas')}
        <section
          class="stack"
          hidden={selected !== 'personas'}
          aria-label="Personas"
        >
          <PersonasSettings
            oncatalogchange={() => personaCatalogGeneration++}
          />
          <div class="session-pick group">
            <Field label="switch persona in session">
              {#snippet control({ id })}
                <Select {id} bind:value={personaSession}>
                  <option value="">choose a session…</option>
                  {#each sessions.list as session (session.id)}
                    <option value={session.id}>
                      {session.name || 'untitled session'}
                    </option>
                  {/each}
                </Select>
              {/snippet}
            </Field>
          </div>
          {#if personaPickedSession}
            {#key personaPickedSession.id}
              <PersonaSessionSwitch
                session={personaPickedSession}
                catalogGeneration={personaCatalogGeneration}
              />
            {/key}
          {/if}
        </section>
      {/if}
      {#if visited.includes('accounts')}
        <section hidden={selected !== 'accounts'} aria-label="providers">
          <AccountsSettings active={selected === 'accounts'} onopen={choose} />
        </section>
      {/if}
      {#each contributed as pane (pane.id)}
        {#if visited.includes(pane.id)}
          <section hidden={selected !== pane.id} aria-label={pane.label}>
            {#if pane.hasAccount && pane.owner && auth}
              <ToolSignIns owner={pane.owner} {auth} onrefresh={refreshPanes} />
            {/if}
            {#if pane.screen}{#key pane.off}<pane.screen
                  active={selected === pane.id}
                  onopen={choose}
                />{/key}{/if}
          </section>
        {/if}
      {/each}
      {#if editorOpened}
        <section hidden={!showFields} aria-label="Extension settings">
          <ConfigurationSettings
            owner={extension?.owner}
            ondirty={(value) => (configurationDirty = value)}
            onbusy={(value) => (configurationSaving = value)}
          />
        </section>
      {/if}
    </div>
  </div>
</section>

<style>
  .settings {
    height: 100%;
    min-height: 0;
    container: settings / inline-size;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale));
    background: var(--surface);
  }
  .page {
    display: grid;
    grid-template: minmax(0, 1fr) / auto minmax(0, 1fr);
    height: 100%;
  }
  .page.with-header {
    grid-template-rows: auto minmax(0, 1fr);
  }
  header {
    grid-column: 1 / -1;
    display: flex;
    align-items: center;
    gap: var(--space-4);
    padding: var(--space-5) var(--space-7);
    border-bottom: 1px solid var(--line);
  }
  /* The close button hangs into the padding, so its x lines up with the content edge. */
  header > :global(.btn:last-child) {
    margin-inline-end: calc(-1 * var(--inset));
  }
  .identity {
    display: flex;
    flex: 1;
    align-items: center;
    gap: var(--space-4);
    min-width: 0;
  }
  .spark {
    color: var(--accent);
    font-size: calc(var(--type-2xl) * var(--ui-scale));
    line-height: 1;
  }
  h1 {
    margin: 0;
    font-size: calc(var(--type-2xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
    letter-spacing: -0.01em;
  }
  .saving {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  /* The rail's grid column follows the sidebar's own width as it folds. */
  .rail {
    display: flex;
    min-height: 0;
  }
  .picker {
    display: none;
  }
  nav {
    display: grid;
    gap: var(--space-5);
  }
  .nav-group {
    display: grid;
    gap: 1px;
  }
  /* The artifact's sidebar row: 30px, padded by the rail's row inset, so a
     folded rail centres the icon. */
  nav button {
    position: relative;
    display: flex;
    align-items: center;
    gap: var(--space-5);
    width: 100%;
    min-height: 30px;
    padding: var(--space-2) var(--sidebar-row-px);
    color: var(--text);
    font: inherit;
    text-align: start;
    white-space: nowrap;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  nav button:hover {
    background: var(--hover);
  }
  nav button:focus-visible {
    background: var(--hover);
    outline-offset: -2px;
  }
  nav button[aria-current='page'] {
    color: var(--accent);
    background: var(--accent-soft);
  }
  nav button :global(.icon) {
    color: var(--muted);
  }
  nav button[aria-current='page'] :global(.icon) {
    color: var(--accent);
  }
  .draft {
    margin-inline-start: auto;
    color: var(--accent);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
  }
  /* Folded, the unsaved mark rides on the icon's corner. */
  nav button[title] .draft {
    position: absolute;
    top: 2px;
    inset-inline-end: 4px;
  }

  /* Sections' sticky footers (Save/Revert) span this padding, so they read it. */
  .content {
    --content-pad-x: 28px;
    --content-pad-bottom: var(--space-8);
    display: flex;
    flex-direction: column;
    gap: 22px;
    min-width: 0;
    padding: var(--space-7) var(--content-pad-x) var(--content-pad-bottom);
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
  }
  /* A pane with nothing to show for this extension takes no gap. */
  .content > [hidden],
  .content > section:not(:has(*)) {
    display: none;
  }
  /* A quiet button hangs into the padding by its own inset. */
  /* The chevron's glyph sits 4px inside its box, so it hangs 4px further. */
  .content > :global(.back) {
    align-self: flex-start;
    margin: 0 0 calc(-1 * var(--space-5))
      calc(-1 * var(--inset) - var(--space-2));
  }
  /* The extensions list scrolls inside itself (sticky shelf headings), so the
     page gives it the height left under the section heading. */
  .content.fill {
    overflow: hidden;
    padding-bottom: 0;
  }
  /* The list pads itself by 18px; pull it out so its rows line up with the heading. */
  section.fill:not([hidden]) {
    flex: 1;
    min-height: 0;
    margin: 0 -18px;
  }
  .inventory-error {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
    margin: 0;
    color: var(--muted);
  }
  .confirmation {
    display: grid;
    grid-template-columns: auto 1fr;
    gap: 2px var(--space-5);
    align-items: start;
    padding: 10px 12px;
    background: var(--danger-soft);
    border-radius: var(--r-lg);
  }
  .confirmation > :global(.icon) {
    grid-row: span 2;
    margin-top: 1px;
    color: var(--danger);
  }
  .confirmation p {
    grid-column: 2;
    margin: 0;
    color: color-mix(in oklab, var(--text) 88%, var(--surface));
  }
  .confirmation-actions {
    display: flex;
    flex-wrap: wrap;
    grid-column: 2;
    gap: var(--space-4);
    margin-top: var(--space-4);
  }
  .connection-note {
    max-width: 64ch;
    margin: 0;
    line-height: 1.5;
  }
  .connection-actions {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-4);
  }
  .error {
    margin: 0;
    color: var(--danger);
  }
  .quiet {
    margin: 0;
    padding: 6px 0;
    color: var(--muted);
  }
  .directory {
    display: grid;
    gap: var(--space-6);
  }
  /* Search and the two tools are one toolbar of peers, 8px apart. */
  .toolbar {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-4);
  }
  .toolbar :global(.find) {
    flex: 0 1 320px;
  }
  /* Rows hang into the padding by their own inset, so icons line up with the heading. */
  .destinations {
    display: grid;
    gap: 1px;
    margin-inline: calc(-1 * var(--space-4));
  }
  .destinations button {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    width: 100%;
    min-height: var(--h-md);
    /* The chevron's glyph sits 5px inside its box, so the end padding is 5px
       less: its ink then meets the content edge as the icon's does at the start. */
    padding: 6px 3px 6px var(--space-4);
    color: var(--text);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  .destinations button:hover,
  .destinations button:focus-visible {
    background: var(--hover);
  }
  .destinations button:focus-visible {
    outline-offset: -2px;
  }
  .destinations .ext-icon {
    display: inline-flex;
    flex: none;
    color: var(--muted);
  }
  .destinations .label {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .destinations button.off .label {
    color: var(--muted);
  }
  .destinations button.off .ext-icon {
    opacity: 0.55;
  }
  .destinations button :global(.chevron) {
    color: var(--faint);
    transition: color var(--dur-quick) ease;
  }
  .destinations button:is(:hover, :focus-visible) :global(.chevron) {
    color: var(--muted);
  }
  .session-pick {
    max-width: 320px;
  }
  .stack {
    display: flex;
    flex-direction: column;
    gap: 22px;
  }
  /* A group after the first starts at a rule, as SettingsPanel draws it. */
  .session-pick.group {
    max-width: none;
    padding-top: 22px;
    border-top: 1px solid var(--line);
  }
  .session-pick.group > :global(*) {
    max-width: 320px;
  }
  @container settings (max-width: 700px) {
    .page {
      grid-template: auto minmax(0, 1fr) / minmax(0, 1fr);
    }
    .page.with-header {
      grid-template-rows: auto auto minmax(0, 1fr);
    }
    header {
      padding: max(var(--space-5), env(safe-area-inset-top)) var(--space-7)
        var(--space-5);
    }
    .rail {
      display: none;
    }
    .picker {
      display: block;
      padding: 10px var(--space-7);
      background: var(--rail);
      border-bottom: 1px solid var(--line);
    }
    .content {
      --content-pad-x: var(--space-7);
      --content-pad-bottom: max(var(--space-8), env(safe-area-inset-bottom));
      padding-top: var(--space-7);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    nav button,
    .destinations button,
    .destinations button :global(.chevron) {
      transition: none;
    }
  }
</style>
