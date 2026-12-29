// The guide daemon's answers, by method and path. Each is typed against the
// API, so a change to what the client reads fails the guide's check.
import type { components } from '../../src/lib/api.gen';
import {
  artifacts,
  families,
  histories,
  listed,
  queued,
  questions,
  sessions,
  started,
} from './data';
import { statsNow, wrappedNow } from './stats';

type Schema = components['schemas'];
type Route = [
  method: string,
  path: RegExp,
  answer: (match: string[], url: URL) => unknown,
];

/** The listed sessions a search finds, by name or by what their transcript says. */
function found(search: string): Schema['SessionSummary'][] {
  const wanted = search.toLowerCase();
  return listed.flatMap((session) => {
    if (session.name.toLowerCase().includes(wanted)) return [session];
    const said = (histories[session.id] ?? [])
      .flatMap((entry) => entry.content)
      .map((part) => ('text' in part ? String(part.text) : ''))
      .find((text) => text.toLowerCase().includes(wanted));
    return said && wanted.length >= 3
      ? [{ ...session, search_match: said.slice(0, 400) }]
      : [];
  });
}

const catalog: Schema['Catalog'] = {
  discovery: null,
  discovery_failure: null,
  loaded: { revision: 'guide', commands: [], next: null },
};

const models: Schema['ModelPage'] = {
  items: [
    {
      id: 'claude-opus-5',
      label: 'Claude Opus 5',
      efforts: ['low', 'medium', 'high', 'max'],
      default_effort: 'high',
      default_context_tokens: 200_000,
      effective_context_tokens: 200_000,
      max_context_tokens: 1_000_000,
      max_output_tokens: 64_000,
      input_modalities: ['text', 'image'],
      raised: false,
      cache_policy: { ttl_seconds: 300, source: null },
      source: 'anthropic',
    },
  ],
  next: null,
};

const context: Schema['ContextSummary'] = {
  state: 'ready',
  snapshot_id: null,
  captured_at: null,
  provider: 'anthropic',
  model: 'claude-opus-5',
  protocol: 'responses',
  compaction: {
    status: 'not_needed',
    strategy: 'rolling',
    trigger_tokens: 160_000,
    input_limit_tokens: 200_000,
    size: null,
    provider_input_tokens: 124_000,
    provider_cached_input_tokens: 118_000,
    before_items: null,
    after_items: null,
    source: null,
  },
  sections: [],
  window: {
    context_window: null,
    model_context_tokens: 200_000,
    effective_context_tokens: 200_000,
    source: 'model',
    message: '',
  },
  reason: null,
};

const providers: Schema['ProviderSettings'] = {
  default_profile: 'anthropic',
  profiles: {
    anthropic: {
      extension: 'anthropic',
      endpoint: null,
      protocol: 'responses',
      model: 'claude-opus-5',
      effort: null,
      image_edge: null,
      account_id: null,
      account_ids: null,
      rotation: 'failover',
      project: null,
      location: null,
      has_key: true,
    },
  },
};

const auth: Schema['Auth'] = { providers: [], accounts: [] };

// The services a chat reads beside its transcript: the mail queue and questions.
const extensions: Schema['ExtensionSettingsRead'] = {
  defaults: {},
  inventory: ['mail', 'questions', 'artifacts'].map((id) => ({
    id,
    description: '',
    requires: [],
    enabled: true,
    quarantined: false,
    diagnostic: null,
  })),
};

const queue = (
  items: Schema['QueueItem'][] = [],
): Schema['QueueCollection'] => ({
  items,
  total: items.length,
  limit: 50,
  page: {
    title: 'queue',
    empty_state: '',
    rows: [],
    glance: null,
    actions: [],
    summary: '',
  },
});

const mcp: Schema['MCPSettings'] = { definitions: {} };
const declared: Schema['DeclaredSettings'] = { sections: [] };

const paired: Schema['IrohBrowsers'] = {
  web_url: 'https://albedo.example',
  relay: 'https://relay.example',
  relay_source: 'automatic',
  enabled: true,
  measures_relay: false,
  browsers: [
    {
      id: 'phone',
      name: "ana's phone",
      paired_at: Math.floor(Date.now() / 1000) - 86_400 * 3,
      last_connected_at: Math.floor(Date.now() / 1000) - 120,
    },
  ],
};

const computers: Schema['MeshMembership'] = {
  enabled: true,
  self: { id: 'd'.repeat(64), name: 'desk' },
  peers: [
    { id: 'a'.repeat(64), name: 'studio', online: true },
    { id: 'b'.repeat(64), name: 'attic', online: false },
  ],
  pending: [{ id: 'c'.repeat(64), name: 'laptop', code: 'f380cf93' }],
};

const tiers: Schema['SessionTier'] = {
  tier: null,
  message: 'tier is default (choose a tier, or clear it for the default).',
  support: {
    status: 'supported',
    list: [
      { id: 'standard', label: 'standard', detail: null },
      { id: 'fast', label: 'fast', detail: null },
      { id: 'ultrafast', label: 'ultrafast', detail: 'lowest latency' },
    ],
    default: 'standard',
    source: "the provider's tier list",
  },
};

const ui: Schema['UISettings'] = {
  thinking: true,
  tools: true,
  dismissed_notices: [],
  live_output: 'capped',
};

/** A session's saved configuration: it follows the settings' live output. */
function configuration(id: string): Schema['SessionConfiguration'] | undefined {
  const session = sessions.find((s) => s.id === id);
  if (!session) return undefined;
  return {
    id,
    name: session.name,
    workspace: session.workspace,
    provider_profile: session.provider_profile,
    model: session.model,
    effort: session.effort,
    fast: session.fast,
    context_window: null,
    live_output: null,
    preferences: { pinned: false, pin_order: null, archived: false },
    selection: { extensions: {}, skills: {}, instructions: {}, mcp: {} },
    revision: '0',
  };
}

const routes: Route[] = [
  [
    'GET',
    /^\/sessions$/,
    (_, url) => {
      const by = url.searchParams.get('started_by');
      const root = url.searchParams.get('family_id');
      return {
        items: by
          ? (started[by] ?? [])
          : root
            ? (families[root] ?? [])
            : found(url.searchParams.get('search') ?? ''),
        next: null,
      };
    },
  ],
  ['GET', /^\/sessions\/([^/]+)$/, ([id]) => sessions.find((s) => s.id === id)],
  [
    'GET',
    /^\/sessions\/([^/]+)\/history$/,
    ([id]) => {
      const items = histories[id] ?? [];
      return {
        items,
        older: null,
        newer: null,
        high_water: items.at(-1)?.position ?? 0,
      };
    },
  ],
  ['GET', /^\/sessions\/[^/]+\/catalog$/, () => catalog],
  ['GET', /^\/sessions\/[^/]+\/context$/, () => context],
  ['GET', /^\/sessions\/([^/]+)\/configuration$/, ([id]) => configuration(id)],
  ['GET', /^\/sessions\/[^/]+\/tier$/, () => tiers],
  [
    'GET',
    /^\/extensions\/questions\/sessions\/([^/]+)$/,
    ([id]) => ({ sets: questions.filter((set) => set.session_id === id) }),
  ],
  [
    'GET',
    /^\/extensions\/artifacts\/items$/,
    (_, url) => {
      const by = url.searchParams.get('session');
      return {
        items: artifacts.filter((made) => !by || made.session_id === by),
        next: null,
      };
    },
  ],
  ['GET', /^\/models$/, () => models],
  ['GET', /^\/settings\/providers$/, () => providers],
  ['GET', /^\/auth$/, () => auth],
  ['GET', /^\/settings\/ui$/, () => ui],
  ['GET', /^\/settings\/extensions$/, () => extensions],
  ['GET', /^\/settings\/mcp$/, () => mcp],
  ['GET', /^\/settings\/extension_settings$/, () => declared],
  ['GET', /^\/server\/iroh\/browsers$/, () => paired],
  ['GET', /^\/server\/mesh\/membership$/, () => computers],
  ['GET', /^\/stats$/, statsNow],
  ['GET', /^\/wrapped$/, wrappedNow],
  ['PUT', /^\/wrapped\/\d+\/seen$/, () => null],
  [
    'GET',
    /^\/extensions\/mail\/sessions\/([^/]+)\/queue$/,
    ([id]) => queue(queued[id]),
  ],
];

/** The fixture answer for a request, or undefined when the guide has none. */
export function answer(method: string, url: URL): unknown {
  for (const [want, path, reply] of routes) {
    if (want !== method) continue;
    const match = path.exec(url.pathname);
    if (match) return reply(match.slice(1), url);
  }
  return undefined;
}
