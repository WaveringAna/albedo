import type {
  Account,
  LoginProvider,
  ProviderSettings,
  ProviderSettingsPatch,
} from '../api';

// What the providers page knows about each extension that answers models,
// mirroring the TUI's /login tables (cli/internal/tui/login_provider.go):
// how a provider is named, and how a new setup (a daemon profile) for it is
// made. The daemon validates everything; this only words and pre-fills.

export type Profile = ProviderSettings['profiles'][string];

/** A way to connect a provider: a sign-in the daemon offers, or a key form. */
export type ConnectOption = {
  id: string;
  label: string;
  detail: string;
  extension: string;
  /** Profile name the first setup gets. */
  name: string;
  /** The daemon runs this sign-in (`GET /auth` provider id). */
  login?: string;
  /** Key forms: the endpoint to start from; absent when the extension knows its own. */
  endpoint?: string;
  /** Fixed wire protocol; absent lets the person choose (OpenAI-compatible). */
  protocol?: 'responses' | 'chat_completions';
  api?: 'messages' | 'converse';
  /** The key may stay empty: the daemon host's environment supplies one. */
  optional?: boolean;
  /** Asks for a cloud project and location instead of a key. */
  scoped?: boolean;
  /** False when its setups cannot run a session, only score lines. */
  chat?: false;
  /**
   * An external agent runs the setup's turns: its form starts from this, and
   * asks for no key or endpoint because the agent signs in by itself.
   */
  agent?: {
    command: string[];
    flavor: AgentFlavor | null;
  };
};

const labels: Record<string, string> = {
  honcho: 'Honcho',
  colab: 'Google Colab',
  claude: 'Claude',
  codex: 'ChatGPT',
  // A profile saved for the extension Albedo no longer has.
  antigravity: 'Antigravity (removed)',
  openai: 'OpenAI-compatible',
  'albedo-proxy': 'albedo',
  nexus: 'Fireworks',
  'anthropic-api': 'Anthropic-compatible',
  'opencode-go': 'OpenCode Go',
  'opencode-zen': 'OpenCode Zen',
  mistral: 'Mistral',
  perplexity: 'Perplexity',
  bedrock: 'Amazon Bedrock',
  vertex: 'Google Vertex AI',
  'github-copilot': 'GitHub Copilot',
  'google-ai-studio': 'Google AI Studio',
  acp: 'ACP agent',
  stencil: 'Stencil',
};

export const providerLabel = (extension: string, declared?: string) =>
  Object.hasOwn(labels, extension) ? labels[extension] : declared || extension;

/**
 * The sign-in services the accounts page leads with, in this order: what a
 * service is called and which models it brings. One table, so the wording is
 * easy to change; it matches the TUI's (cli/internal/tui).
 */
export const services: {
  extension: string;
  label: string;
  blurb: string;
  note?: string;
  again?: string;
  /** appended to the sign-out text, and only when the last account goes. */
  kept?: string;
}[] = [
  { extension: 'claude', label: 'Claude', blurb: 'Opus, Sonnet, Haiku' },
  { extension: 'codex', label: 'ChatGPT', blurb: 'Astra, Sol, Terra, Luna' },
  {
    extension: 'nexus',
    label: 'Fireworks Nexus',
    blurb: 'router models with fast and spot tiers',
    note: "Signing in replaces the nexus CLI's key. Browser keys last 7 days.",
    again:
      'Sign in as the same user to keep your place in the rotation. A different user joins it.',
    kept: 'The nexus CLI keeps its own key.',
  },
];

/** Extensions whose API keys are saved as accounts rather than on the profile. */
export const keyAccountExtensions = new Set([
  'openai',
  'albedo-proxy',
  'nexus',
  'anthropic-api',
  'opencode-go',
  'perplexity',
  'mistral',
  'google-ai-studio',
  'stencil',
]);

/** Generic extensions always show their setups by name: each is a different service. */
export const generic = (extension: string) =>
  extension === 'openai' ||
  extension === 'albedo-proxy' ||
  extension === 'anthropic-api';

export const keyForms: ConnectOption[] = [
  {
    id: 'albedo-proxy',
    label: 'albedo',
    detail: "another albedo's models",
    extension: 'albedo-proxy',
    name: 'albedo',
    endpoint: '',
    protocol: 'responses',
  },
  {
    id: 'anthropic-api',
    label: 'Anthropic-compatible',
    detail: 'any endpoint, with your own bearer token',
    extension: 'anthropic-api',
    name: 'anthropic-api',
    endpoint: 'https://api.anthropic.com/v1',
    protocol: 'chat_completions',
  },
  {
    id: 'anthropic',
    label: 'Anthropic API',
    detail: 'API key · Claude models',
    extension: 'claude',
    name: 'anthropic',
    protocol: 'chat_completions',
  },
  {
    id: 'nexus',
    label: 'Fireworks',
    detail: 'router models with ultrafast, spot and flex tiers',
    extension: 'nexus',
    name: 'nexus',
    endpoint: 'https://api.fireworks.ai/inference/v1',
    protocol: 'responses',
  },
  {
    id: 'openrouter',
    label: 'OpenRouter',
    detail: 'models from many providers',
    extension: 'openai',
    name: 'openrouter',
    endpoint: 'https://openrouter.ai/api/v1',
    protocol: 'chat_completions',
  },
  {
    id: 'opencode-go-key',
    label: 'OpenCode Go',
    detail: 'API key · Qwen, GLM, Kimi, DeepSeek',
    extension: 'opencode-go',
    name: 'opencode-go',
    endpoint: 'https://opencode.ai/inference/go/v1',
    protocol: 'chat_completions',
  },
  {
    id: 'opencode-zen',
    label: 'OpenCode Zen',
    detail: 'free models need no key',
    extension: 'opencode-zen',
    name: 'opencode-zen',
    endpoint: 'https://opencode.ai/zen/v1',
    protocol: 'chat_completions',
    optional: true,
  },
  {
    id: 'mistral-key',
    label: 'Mistral',
    detail: 'API key · Mistral, Devstral, Magistral',
    extension: 'mistral',
    name: 'mistral',
    endpoint: 'https://api.mistral.ai/v1',
    protocol: 'chat_completions',
  },
  {
    id: 'perplexity',
    label: 'Perplexity',
    detail: 'agent API and web search',
    extension: 'perplexity',
    name: 'perplexity',
    endpoint: 'https://api.perplexity.ai/v1',
    protocol: 'responses',
  },
  {
    id: 'ollama',
    label: 'Ollama Cloud',
    detail: 'ollama.com cloud models',
    extension: 'openai',
    name: 'ollama-cloud',
    endpoint: 'https://ollama.com/v1',
    protocol: 'chat_completions',
  },
  {
    id: 'alibaba',
    label: 'Alibaba',
    detail: 'Qwen, DeepSeek, GLM',
    extension: 'openai',
    name: 'alibaba',
    endpoint:
      'https://token-plan.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1',
    protocol: 'chat_completions',
  },
  {
    id: 'embeddings',
    label: 'Embedding server',
    detail: 'an OpenAI-compatible endpoint that only embeds',
    extension: 'openai',
    name: 'embeddings',
    endpoint: '',
    protocol: 'chat_completions',
    optional: true,
    chat: false,
  },
  {
    id: 'stencil',
    label: 'Stencil',
    detail: 'picks the lines that answer a question; no chat',
    extension: 'stencil',
    name: 'stencil',
    endpoint: 'https://cloud.stencil.so/v1',
    protocol: 'chat_completions',
    chat: false,
  },
  {
    id: 'bedrock',
    label: 'Amazon Bedrock',
    detail: 'AWS credentials on the daemon host',
    extension: 'bedrock',
    name: 'bedrock',
    protocol: 'chat_completions',
    optional: true,
  },
  {
    id: 'google-ai-studio',
    label: 'Google AI Studio',
    detail: 'API key · Gemini models',
    extension: 'google-ai-studio',
    name: 'google-ai-studio',
    endpoint: 'https://generativelanguage.googleapis.com/v1beta',
    protocol: 'chat_completions',
    optional: true,
  },
  {
    id: 'vertex',
    label: 'Google Vertex AI',
    detail: 'application default credentials',
    extension: 'vertex',
    name: 'vertex',
    protocol: 'chat_completions',
    scoped: true,
  },
  {
    id: 'openai',
    label: 'OpenAI-compatible',
    detail: 'any endpoint, with your own API key',
    extension: 'openai',
    name: 'openai',
    endpoint: 'https://api.openai.com/v1',
  },
];

/**
 * The external agents a setup can start. Each is asked for its own models
 * once its form is confirmed, so none are listed here.
 */
export const agentForms: ConnectOption[] = [
  {
    id: 'agy',
    label: 'Antigravity',
    detail: 'Gemini and Claude models',
    extension: 'acp',
    name: 'agy',
    protocol: 'responses',
    agent: { command: ['agy', 'acp'], flavor: 'antigravity' },
  },
  {
    id: 'omp',
    label: 'omp',
    detail: 'the oh-my-pi coding agent',
    extension: 'acp',
    name: 'omp',
    protocol: 'responses',
    agent: { command: ['omp', 'acp'], flavor: 'omp' },
  },
  {
    id: 'acp',
    label: 'Other ACP agent',
    detail: 'any CLI that speaks the Agent Client Protocol',
    extension: 'acp',
    name: 'agent',
    protocol: 'responses',
    agent: { command: [], flavor: null },
  },
];

/** The agents the daemon starts in a way of their own, one for each flavor. */
export const knownAgents = agentForms.filter((form) => form.agent?.flavor);

const knownAgent = (flavor?: AgentFlavor | null) =>
  flavor
    ? knownAgents.find((form) => form.agent?.flavor === flavor)
    : undefined;

/** What the page calls an agent of `flavor`, or null for one with none. */
export const agentLabel = (flavor?: AgentFlavor | null): string | null =>
  knownAgent(flavor)?.label ?? null;

/** A setup of a known agent in one line, such as `omp · <model>`, or null for any other. */
export function agentSummary(
  flavor: AgentFlavor | null | undefined,
  model: string,
): string | null {
  const label = agentLabel(flavor);
  return label && `${label} · ${model}`;
}

/** What a list calls the setup `name`: a known agent's label under the name its form suggests, else `name`. */
export function agentTitle(name: string, flavor?: AgentFlavor | null): string {
  const known = knownAgent(flavor);
  return known?.name === name ? known.label : name;
}

/** Sign-ins first (what most people want), then key forms, then agents; service sign-ins are not providers. */
export function connectOptions(providers: LoginProvider[]): ConnectOption[] {
  const signIns = providers
    .filter(
      (provider) =>
        provider.kind === 'model' &&
        provider.flows.some((flow) => flow === 'browser' || flow === 'manual'),
    )
    .map((provider): ConnectOption => ({
      id: `login:${provider.id}`,
      label: providerLabel(provider.id, provider.label),
      detail: provider.detail || 'sign in',
      extension: provider.id,
      name: provider.id,
      login: provider.id,
      protocol: provider.id === 'codex' ? 'responses' : 'chat_completions',
    }));
  return [...signIns, ...keyForms, ...agentForms];
}

/** The first free profile name starting from `base`: claude, claude-2, … */
export function freeName(base: string, taken: Iterable<string>): string {
  const used = new Set(taken);
  if (!used.has(base)) return base;
  for (let n = 2; ; n++) if (!used.has(`${base}-${n}`)) return `${base}-${n}`;
}

export const validName = (name: string) =>
  /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/.test(name);

/** The accounts a setup may use: its extension's, and for key accounts the same endpoint. */
export function accountsFor(profile: Profile, accounts: Account[]): Account[] {
  return accounts.filter(
    (account) =>
      account.provider === profile.extension &&
      (account.kind !== 'key' ||
        !account.endpoint ||
        !profile.endpoint ||
        account.endpoint === profile.endpoint),
  );
}

/** How a setup chooses its account, in the page's words. */
export type AccountUse =
  | { kind: 'auto' }
  | { kind: 'pin'; id: string }
  | { kind: 'rotate'; ids: string[] };

export function accountUse(profile: Profile): AccountUse {
  if (profile.account_ids?.length)
    return { kind: 'rotate', ids: profile.account_ids };
  if (profile.account_id) return { kind: 'pin', id: profile.account_id };
  return { kind: 'auto' };
}

/** What Automatic resolves to: the profile's own key, else the provider's first account. */
export function automatic(profile: Profile, accounts: Account[]): string {
  if (profile.has_key) return 'the key saved on this setup';
  const first = accountsFor(profile, accounts)[0];
  return first ? first.label : 'no account yet';
}

// A setup whose turns an external agent runs (the `acp` extension): how its
// form reads and writes the profile's `agent`. The daemon validates all of
// it; this only turns what a person types into the patch and back. It
// mirrors the TUI's form (cli/internal/tui/screens/settings/accounts/login_provider.go).

export type Agent = NonNullable<ProviderSettings['profiles'][string]['agent']>;
export type AgentFlavor = NonNullable<Agent['flavor']>;
export type AgentChange = NonNullable<
  NonNullable<NonNullable<ProviderSettingsPatch['profiles']>[string]>['agent']
>;

/** The form's fields, each as the text a person edits. */
export type AgentDraft = {
  command: string;
  flavor: '' | AgentFlavor;
  /** One `KEY=value` or `KEY=$VAR` per line. */
  environment: string;
  fallback: string;
};

/** Where an agent's credentials come from, since no field asks for any. */
export const agentSignIn =
  "The agent keeps its own sign-in, and Albedo keeps no key or account for it. Continuing asks the agent which models it has. One that is not signed in may open its sign-in in a browser on the daemon's machine.";

/** What saving a setup that already exists does: it asks the agent nothing. */
export const agentEditing =
  'The agent keeps its own sign-in. Saving changes how it starts and asks it nothing.';

const variableName = /^[A-Za-z_][A-Za-z0-9_]*$/;

const quote = (arg: string) =>
  arg !== '' && !/[\s'"\\]/.test(arg)
    ? arg
    : `'${arg.replaceAll("'", `'\\''`)}'`;

/** A command line split on spaces, honouring quotes and backslashes, without a shell. */
export function splitCommand(line: string): string[] | null {
  const args: string[] = [];
  let current = '';
  let inArg = false;
  let quoted = '';
  let escaped = false;
  for (const char of line) {
    if (escaped) {
      current += char;
      escaped = false;
    } else if (char === '\\' && quoted !== "'") {
      escaped = inArg = true;
    } else if (quoted) {
      if (char === quoted) quoted = '';
      else current += char;
    } else if (char === "'" || char === '"') {
      quoted = char;
      inArg = true;
    } else if (/\s/.test(char)) {
      if (inArg) args.push(current);
      current = '';
      inArg = false;
    } else {
      current += char;
      inArg = true;
    }
  }
  if (quoted || escaped) return null;
  if (inArg) args.push(current);
  return args;
}

/** The form for `agent`: a saved one, or what a new setup starts from. */
export function agentDraft(agent?: Partial<Agent> | null): AgentDraft {
  return {
    command: (agent?.command ?? []).map(quote).join(' '),
    flavor: agent?.flavor ?? '',
    environment: Object.entries(agent?.environment ?? {})
      .sort(([a], [b]) => a.localeCompare(b))
      .map(([name, value]) =>
        value.source === 'env'
          ? `${name}=$${value.value}`
          : `${name}=${value.value}`,
      )
      .join('\n'),
    fallback: agent?.fallback ?? '',
  };
}

/**
 * The change that makes the saved agent hold what the form does: an empty
 * field is removed, and so is a variable `saved` holds that the form no
 * longer names. It names neither `mode` nor `models`, which no field edits,
 * so what a person wrote of them by hand stays. A string is what is wrong
 * with the form.
 */
export function agentChange(
  draft: AgentDraft,
  saved?: Agent | null,
): AgentChange | string {
  const command = splitCommand(draft.command);
  if (!command?.length || !command[0].trim())
    return 'Enter the command that starts the agent, such as agy acp.';
  const environment: NonNullable<AgentChange['environment']> = {};
  for (const name of Object.keys(saved?.environment ?? {}))
    environment[name] = null;
  for (const line of draft.environment.split('\n')) {
    const entry = line.trim();
    if (!entry) continue;
    const at = entry.indexOf('=');
    const name = at < 0 ? '' : entry.slice(0, at).trim();
    if (!variableName.test(name))
      return 'Write the environment as KEY=value or KEY=$VAR, one per line.';
    const value = entry.slice(at + 1);
    environment[name] =
      value.startsWith('$') && variableName.test(value.slice(1))
        ? { source: 'env', value: value.slice(1) }
        : { source: 'literal', value };
  }
  return {
    command,
    environment,
    flavor: draft.flavor || null,
    fallback: draft.fallback || null,
  };
}

/** The setups an agent setup may fall back to: every other one no agent runs. */
export const fallbacksFor = (
  profiles: ProviderSettings['profiles'],
  name: string,
): string[] =>
  Object.keys(profiles)
    .filter((other) => other !== name && !profiles[other].agent)
    .sort();
