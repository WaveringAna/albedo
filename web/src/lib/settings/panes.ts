import type { Component } from 'svelte';
import { providerLabel } from './providers';
import type { Auth, GlobalExtension, DeclaredSettingsSection } from '../api';
import Ask from './AskSettings.svelte';
import Discord from './DiscordSettings.svelte';
import LocalModels from './LocalModelsSettings.svelte';
import Mcp from './McpSettings.svelte';
import Search from './WebSearchSettings.svelte';
import Webhooks from './WebhooksSettings.svelte';

export interface Destination {
  id: string;
  label: string;
  description: string;
  owner?: string;
  hasAccount?: boolean;
  hasFields?: boolean;
  /** The extension is installed but not on globally (or did not install). */
  off?: boolean;
  screen?: Component<{ active: boolean; onopen: (id: string) => void }>;
}

// Rich screens implement interactions specific to a service. Declared fields
// use the shared editor and need no entry here.
const services = new Map<
  string,
  {
    label: string;
    description: string;
    screen: NonNullable<Destination['screen']>;
  }
>([
  [
    'ask',
    {
      label: 'ask',
      description: 'Choose what finds the lines that answer a question.',
      screen: Ask,
    },
  ],
  [
    'discord',
    {
      label: 'Discord',
      description: 'Connect Discord channels and direct messages to a session.',
      screen: Discord,
    },
  ],
  [
    'export',
    {
      label: 'local models',
      description: 'Models albedo runs on its own machine, for exports.',
      screen: LocalModels,
    },
  ],
  [
    'mcp',
    {
      label: 'MCP servers',
      description: 'Open sessions pick up a change on their next turn.',
      screen: Mcp,
    },
  ],
  [
    'webhooks',
    {
      label: 'webhooks',
      description: 'Wake a session when a service sends a signed event.',
      screen: Webhooks,
    },
  ],
  [
    'web-search',
    {
      label: 'web search',
      description: 'Providers are tried in order until one returns results.',
      screen: Search,
    },
  ],
]);

export function settingsPanes(
  inventory: GlobalExtension[],
  sections: DeclaredSettingsSection[],
  auth: Auth | null,
): Destination[] {
  const byOwner = new Map(sections.map((section) => [section.name, section]));
  const installed = new Map(inventory.map((owner) => [owner.id, owner]));
  const off = (id: string) => {
    const owner = installed.get(id);
    return !!owner && (!owner.enabled || owner.quarantined);
  };
  const panes: Destination[] = [];
  for (const owner of inventory) {
    const service = services.get(owner.id);
    const section = byOwner.get(owner.id);
    const hasFields = !!section?.fields.length;
    const metadata = service ?? (hasFields ? section : undefined);
    if (metadata)
      panes.push({
        id: service ? owner.id : 'fields/' + owner.id,
        owner: owner.id,
        label: metadata.label,
        description: metadata.description,
        screen: service?.screen,
        hasFields,
        off: off(owner.id),
      });
  }
  const owners = new Set([
    ...(auth?.providers ?? [])
      .filter((p) => p.kind === 'service')
      .map((p) => p.id),
    ...(auth?.accounts ?? [])
      .filter((a) => a.kind === 'service')
      .map((a) => a.provider),
  ]);
  for (const owner of owners) {
    const existing = panes.find((p) => p.owner === owner);
    if (existing) existing.hasAccount = true;
    else
      panes.push({
        id: 'account/' + owner,
        owner,
        label: providerLabel(
          owner,
          auth?.providers.find((p) => p.id === owner)?.label,
        ),
        description: '',
        hasAccount: true,
        off: off(owner),
      });
  }
  return panes.sort((a, b) => a.label.localeCompare(b.label));
}
