// Pure logic for the MCP servers settings page: how a server proves who it
// is, what its card says, and the exact PATCH bodies the form produces.
// No runes and no fetches, so node:test can exercise every rule.

import type { McpServer } from '../api/auth';
import type { components } from '../api.gen';

export type { McpServer };
export type McpDefinitionPatch = components['schemas']['MCPDefinitionPatch'];
export type ValueSource = components['schemas']['ValueSource'];

export type ServerTone = 'off' | 'attention' | 'ok' | 'idle';

// The TUI's rules (capability_pages.go:78-80).
export const NAME = /^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/;
export const HEADER = /^[!#$%&'*+.^_`|~0-9A-Za-z-]+$/;
export const ENV = /^[A-Za-z_][A-Za-z_0-9]*$/;

export const DEFAULT_STARTUP_MS = 20_000;
export const DEFAULT_CALL_MS = 60_000;
export const DEFAULT_MAX_CALL_MS = 3_600_000;

export type Credential =
  | { kind: 'oauth' }
  | { kind: 'bearer' }
  | { kind: 'bearer-env'; variable: string }
  | { kind: 'auth-header' }
  | { kind: 'none' }
  | { kind: 'process' };

/**
 * How the server proves who it is, in the order the daemon applies its
 * headers (albedo_mcp.erl http_headers/2): a configured bearer source sets
 * Authorization itself, so it wins over a header of the same name; a header
 * named Authorization (public or stored) switches OAuth off, and so does
 * `oauth: false`.
 */
export function credential(s: McpServer): Credential {
  if (s.transport === 'stdio' || s.transport === 'socket')
    return { kind: 'process' };
  if (s.bearer_token_env_var)
    return { kind: 'bearer-env', variable: s.bearer_token_env_var };
  if (s.secret_presence.bearer_token) return { kind: 'bearer' };
  const names = [...Object.keys(s.headers), ...s.secret_presence.headers].map(
    (name) => name.toLowerCase(),
  );
  if (names.includes('authorization')) return { kind: 'auth-header' };
  if (!s.oauth) return { kind: 'none' };
  return { kind: 'oauth' };
}

/** A server the daemon may sign in for: http, and nothing sends Authorization. */
export const oauthCapable = (s: McpServer) =>
  s.transport === 'http' && credential(s).kind === 'oauth';

/** The page's one nagging condition: on, OAuth-capable, and blocked on the user. */
export const needsSignIn = (s: McpServer) =>
  s.enabled &&
  oauthCapable(s) &&
  (s.auth.state === 'needs_sign_in' || !!s.auth.step_up);

export function tone(s: McpServer): ServerTone {
  if (!s.enabled) return 'off';
  if (needsSignIn(s)) return 'attention';
  if (oauthCapable(s) && s.auth.state === 'signed_in') return 'ok';
  return 'idle';
}

/** The card's state chip; a sign-in in flight reads first. */
export function chip(s: McpServer, signing: boolean): string {
  if (signing) return 'signing in';
  if (!s.enabled) return 'off';
  if (needsSignIn(s))
    return s.auth.step_up ? 'needs wider access' : 'needs sign-in';
  if (oauthCapable(s) && s.auth.state === 'signed_in') return 'signed in';
  if (oauthCapable(s) && s.auth.state === 'signed_out') return 'signed out';
  return 'on';
}

/** Where a server is reached: its URL, its socket path, or its command line. */
export function address(s: McpServer): string {
  if (s.transport === 'http') return s.url ?? '';
  if (s.transport === 'socket') return s.socket ?? '';
  return joinCommand(s.command ?? '', s.arguments);
}

/** Line 2: transport and address, as text — a server's URL is never a link. */
export function summary(s: McpServer): string {
  const where = s.cwd ? ` · in ${s.cwd}` : '';
  return `${s.transport} · ${address(s)}${where}`;
}

/** "renews 09:14" today, "renews 13 Nov 09:14" otherwise. */
function renews(expiresAt: string, now: Date): string {
  const at = new Date(expiresAt);
  const sameDay =
    at.getFullYear() === now.getFullYear() &&
    at.getMonth() === now.getMonth() &&
    at.getDate() === now.getDate();
  const time = at.toLocaleTimeString([], {
    hour: '2-digit',
    minute: '2-digit',
    hour12: false,
  });
  if (sameDay) return time;
  const day = at.toLocaleDateString([], { day: 'numeric', month: 'short' });
  return `${day} ${time}`;
}

/** The auth line under the address, or null when there is nothing to say. */
export function authLine(s: McpServer, now = new Date()): string | null {
  if (s.transport !== 'http') return null;
  const how = credential(s);
  // A leftover auth record from before a token was added says nothing; the
  // daemon ignores OAuth for such a server, so the line names the credential.
  if (how.kind === 'bearer') return 'Uses a saved bearer token';
  if (how.kind === 'bearer-env')
    return `Uses a bearer token from $${how.variable} on the daemon's machine`;
  if (how.kind === 'auth-header') return 'Sends its own Authorization header';
  if (how.kind === 'none') return 'No sign-in';
  if (how.kind !== 'oauth') return null;
  const a = s.auth;
  if (a.state === 'signed_in') {
    const who = a.account ? `Signed in as ${a.account}` : 'Signed in';
    return a.expires_at
      ? `${who} · token renews ${renews(a.expires_at, now)}`
      : who;
  }
  if (a.state === 'needs_sign_in')
    return a.reason ? `Needs sign-in · ${a.reason}` : 'Needs sign-in';
  if (a.state === 'signed_out')
    return 'Signed out · sign in to use its tools again';
  return 'No sign-in asked for. If the server asks, it shows here.';
}

// --- command lines, ported from the TUI's mcp_form.go ---

/** Splits a command line on spaces, honouring quotes and backslash escapes. */
export function splitCommand(line: string): string[] {
  const args: string[] = [];
  let current = '';
  let inArg = false;
  let quote = '';
  let escaped = false;
  for (const r of line) {
    if (escaped) {
      current += r;
      escaped = false;
    } else if (r === '\\' && quote !== "'") {
      escaped = true;
      inArg = true;
    } else if (quote) {
      if (r === quote) quote = '';
      else current += r;
    } else if (r === "'" || r === '"') {
      quote = r;
      inArg = true;
    } else if (r === ' ' || r === '\t') {
      if (inArg) {
        args.push(current);
        current = '';
        inArg = false;
      }
    } else {
      current += r;
      inArg = true;
    }
  }
  if (quote || escaped) throw new Error('unterminated quote');
  if (inArg) args.push(current);
  return args;
}

export function quoteArg(arg: string): string {
  if (arg && !/[ \t'"\\]/.test(arg)) return arg;
  return `'${arg.replaceAll("'", `'\\''`)}'`;
}

export function joinCommand(command: string, args: string[]): string {
  if (!command) return '';
  return [command, ...args].map(quoteArg).join(' ');
}

function cleanName(name: string): string {
  name = name
    .toLowerCase()
    .replace(/[^a-z0-9_-]+/g, '-')
    .replace(/^[-_]+|[-_]+$/g, '');
  return name.slice(0, 64);
}

/** Suggests a name from the host: mcp.linear.app → linear. */
export function nameFromUrl(raw: string): string {
  let parsed: URL;
  try {
    parsed = new URL(raw.trim());
  } catch {
    return '';
  }
  if (!parsed.hostname) return '';
  const labels = parsed.hostname.split('.');
  while (labels.length > 1 && ['mcp', 'api', 'www'].includes(labels[0]))
    labels.shift();
  if (labels.length === 4 && parsed.hostname.replace(/[0-9.]/g, '') === '')
    return cleanName(`mcp-${parsed.hostname.replaceAll('.', '-')}`);
  return cleanName(labels[0]);
}

/** npx -y @modelcontextprotocol/server-filesystem → filesystem. */
export function nameFromCommand(argv: string[]): string {
  if (!argv.length) return '';
  let target = argv[0].split('/').pop() ?? '';
  if (
    [
      'npx',
      'uvx',
      'bunx',
      'pnpx',
      'pipx',
      'node',
      'python',
      'python3',
      'uv',
      'docker',
    ].includes(target)
  ) {
    for (const arg of argv.slice(1)) {
      if (!arg.startsWith('-') && arg !== 'run' && arg !== 'tool') {
        target = arg;
        break;
      }
    }
  }
  target = target.split('/').pop() ?? '';
  const at = target.lastIndexOf('@');
  if (at > 0) target = target.slice(0, at);
  for (const affix of ['server-', 'mcp-server-', 'mcp-'])
    if (target.startsWith(affix)) target = target.slice(affix.length);
  for (const affix of ['-mcp-server', '-mcp', '-server'])
    if (target.endsWith(affix)) target = target.slice(0, -affix.length);
  return cleanName(target);
}

/** /run/user/501/alerts.sock → alerts. */
export function nameFromSocket(path: string): string {
  const file = path.trim().split('/').pop() ?? '';
  return cleanName(file.replace(/\.[^.]*$/, ''));
}

// --- the form's draft ---

export type SourceRow = {
  name: string;
  value: string;
  kept: 'secret' | 'env' | 'plain';
  stored: boolean; // a secret the daemon already holds; value is hidden
};

export type Draft = {
  transport: 'http' | 'stdio' | 'socket';
  url: string;
  socket: string;
  channel: boolean;
  command: string;
  cwd: string;
  name: string;
  nameTouched: boolean;
  signIn: 'oauth' | 'bearer' | 'bearer-env' | 'none';
  token: string;
  tokenStored: boolean;
  removeToken: boolean;
  envVariable: string;
  headers: SourceRow[];
  environment: SourceRow[];
  tools: 'all' | 'only' | 'except';
  toolList: string;
  startupSeconds: string;
  callSeconds: string;
  maxCallSeconds: string;
  clientId: string;
  clientSecret: string;
  clientIssuer: string;
  clientStored: 'configured' | 'registered' | null;
  protocolVersion: '' | '2025-03-26' | '2024-11-05';
  forgetClient: boolean;
  more: boolean;
};

export function draftFor(s?: McpServer): Draft {
  if (!s)
    return {
      transport: 'http',
      url: '',
      socket: '',
      channel: false,
      command: '',
      cwd: '',
      name: '',
      nameTouched: false,
      signIn: 'oauth',
      token: '',
      tokenStored: false,
      removeToken: false,
      envVariable: '',
      headers: [],
      environment: [],
      tools: 'all',
      toolList: '',
      startupSeconds: '',
      callSeconds: '',
      maxCallSeconds: '',
      clientId: '',
      clientSecret: '',
      clientIssuer: '',
      clientStored: null,
      protocolVersion: '',
      forgetClient: false,
      more: false,
    };
  const rows = (
    map: Record<string, ValueSource>,
    stored: string[],
  ): SourceRow[] => [
    ...Object.entries(map).map(([name, ref]) => ({
      name,
      value: ref.source === 'literal' ? ref.value : ref.value,
      kept: ref.source === 'env' ? ('env' as const) : ('plain' as const),
      stored: false,
    })),
    ...stored
      .filter((name) => !(name in map))
      .map((name) => ({
        name,
        value: '',
        kept: 'secret' as const,
        stored: true,
      })),
  ];
  const storedHeaders = s.secret_presence.headers.filter(
    (name) => !(name in s.headers),
  );
  const how = credential(s);
  return {
    transport: s.transport,
    url: s.url ?? '',
    socket: s.socket ?? '',
    channel: s.channel,
    command: s.command ? joinCommand(s.command, s.arguments) : '',
    cwd: s.cwd ?? '',
    name: s.name,
    nameTouched: true,
    signIn:
      how.kind === 'bearer'
        ? 'bearer'
        : how.kind === 'bearer-env'
          ? 'bearer-env'
          : s.oauth
            ? 'oauth'
            : 'none',
    token: '',
    tokenStored: s.secret_presence.bearer_token,
    removeToken: false,
    envVariable: s.bearer_token_env_var ?? '',
    headers: rows(s.headers, storedHeaders),
    environment: rows(s.environment, s.secret_presence.environment),
    tools: s.enabled_tools?.length
      ? 'only'
      : s.disabled_tools.length
        ? 'except'
        : 'all',
    toolList: s.enabled_tools?.length
      ? s.enabled_tools.join(', ')
      : s.disabled_tools.join(', '),
    startupSeconds: String(Math.round(s.startup_timeout_ms / 1000)),
    callSeconds: String(Math.round(s.call_timeout_ms / 1000)),
    maxCallSeconds:
      s.max_call_timeout_ms === null
        ? ''
        : String(Math.round(s.max_call_timeout_ms / 1000)),
    clientId: '',
    clientSecret: '',
    clientIssuer: s.auth.client_issuer ?? '',
    clientStored: s.auth.client,
    protocolVersion: s.protocol_version ?? '',
    forgetClient: false,
    more:
      !!s.enabled_tools?.length ||
      s.disabled_tools.length > 0 ||
      s.startup_timeout_ms !== DEFAULT_STARTUP_MS ||
      s.call_timeout_ms !== DEFAULT_CALL_MS ||
      s.max_call_timeout_ms !== null ||
      s.auth.client === 'configured' ||
      !!s.protocol_version,
  };
}

// --- validation ---

const toolList = (raw: string) =>
  raw
    .split(',')
    .map((tool) => tool.trim())
    .filter(Boolean);

function addressProblem(raw: string): string | undefined {
  if (!raw.trim()) return 'Enter an address starting with http:// or https://';
  let parsed: URL;
  try {
    parsed = new URL(raw.trim());
  } catch {
    return 'Enter an address starting with http:// or https://';
  }
  if (
    (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') ||
    !parsed.hostname
  )
    return 'Enter an address starting with http:// or https://';
  if (parsed.username || parsed.password)
    return 'Leave the username and password out; sign-in happens over OAuth';
  if (parsed.hash)
    return "Leave the fragment out (#…); the server's address is the part before it";
  return undefined;
}

export function problems(
  d: Draft,
  existing: string[],
  editing?: McpServer,
): Partial<Record<keyof Draft | 'form', string>> {
  const out: Partial<Record<keyof Draft | 'form', string>> = {};
  const name = d.name.trim();
  if (!name) out.name = 'Give the server a name';
  else if (!NAME.test(name))
    out.name = 'Use letters, digits, - and _; start with a letter or digit';
  else if (existing.includes(name) && name !== editing?.name)
    out.name = `A server called ${name} already exists; choose another name`;
  if (d.transport === 'http') {
    const address = addressProblem(d.url);
    if (address) out.url = address;
    if (d.signIn === 'bearer-env') {
      if (!ENV.test(d.envVariable))
        out.envVariable = 'Use an environment variable name like API_TOKEN';
    }
    if (d.signIn === 'bearer' && !d.tokenStored && !d.removeToken && !d.token)
      out.token = 'Enter the token, or remove the saved one first';
    const issuer = d.clientIssuer.trim();
    if (d.signIn === 'oauth' && d.clientId.trim() && issuer) {
      const problem = addressProblem(issuer);
      if (problem) out.clientIssuer = problem;
    }
  } else if (d.transport === 'socket') {
    const raw = d.socket.trim();
    if (
      !raw.startsWith('/') ||
      raw.includes('\0') ||
      new TextEncoder().encode(raw).length >= 104
    )
      out.socket = 'Enter an absolute unix socket path shorter than 104 bytes';
  } else {
    let argv: string[];
    try {
      argv = splitCommand(d.command);
    } catch {
      argv = [];
      out.command = 'Check the quotes in the command';
    }
    if (!out.command && !argv.length)
      out.command = 'Enter the command that starts the server';
    if (d.cwd.trim() && !d.cwd.trim().startsWith('/'))
      out.cwd =
        'Enter an absolute path, or leave it empty for the session workspace';
  }
  const seen = (rows: SourceRow[], what: 'headers' | 'environment') => {
    const nameRule = what === 'headers' ? HEADER : ENV;
    const kind = what === 'headers' ? 'header' : 'environment';
    const names = new Set<string>();
    for (const row of rows) {
      const label = row.name.trim();
      if (!label) {
        out[what] = `Every ${kind} entry needs a name; remove the empty ones`;
        return;
      }
      if (!nameRule.test(label)) {
        out[what] =
          what === 'headers'
            ? `“${label}” is not a valid header name`
            : `${label} is not an environment variable name`;
        return;
      }
      if (names.has(label.toLowerCase())) {
        out[what] = `${label} appears twice; keep one`;
        return;
      }
      names.add(label.toLowerCase());
      if (row.kept === 'env' && !ENV.test(row.value)) {
        out[what] =
          `${label}: enter an environment variable name like API_TOKEN`;
        return;
      }
      if (row.value.includes('\n')) {
        out[what] = `${label}: values cannot contain a newline`;
        return;
      }
      if (row.kept === 'secret' && !row.stored && !row.value) {
        out[what] = `${label}: enter the value to store, or remove the row`;
        return;
      }
    }
  };
  if (d.transport === 'http') seen(d.headers, 'headers');
  else seen(d.environment, 'environment');
  const seconds = (raw: string, low: number, high: number) => {
    if (!raw.trim()) return undefined;
    const value = Number(raw);
    if (!Number.isInteger(value) || value < low || value > high)
      return `A whole number of seconds, ${low}–${high}`;
    return undefined;
  };
  const start = seconds(d.startupSeconds, 1, 300);
  if (start) out.startupSeconds = start;
  const call = seconds(d.callSeconds, 1, 3600);
  if (call) out.callSeconds = call;
  const longest = seconds(d.maxCallSeconds, 1, 3600) ?? shorterThanCall(d);
  if (longest) out.maxCallSeconds = longest;
  if (d.tools !== 'all' && !toolList(d.toolList).length)
    out.toolList =
      d.tools === 'only'
        ? 'Name at least one tool'
        : 'Name at least one tool to leave out';
  return out;
}

// --- the PATCH body (§5.3) ---

type SecretPatch = NonNullable<components['schemas']['MCPSecretsPatch']>;

/**
 * The body for one definition. The public shape is sent whole; the maps
 * inside it carry changes only (merge-patch), and secrets only carry keys
 * that change. Never sends the same name non-null in both a public map and
 * the matching secret map.
 */
export function patchFor(d: Draft, editing?: McpServer): McpDefinitionPatch {
  const http = d.transport === 'http';
  const socket = d.transport === 'socket';
  let argv: string[] = [];
  if (!http && !socket) {
    try {
      argv = splitCommand(d.command);
    } catch {
      argv = []; // problems() already names this; the store blocks the save
    }
  }
  const secrets: SecretPatch = {};
  // bearer token
  if (http && d.signIn === 'bearer') {
    // [remove saved token] clears tokenStored in the form, so the stored
    // token is read from the server being edited, not from the draft.
    if (d.token) secrets.bearer_token = d.token;
    else if (d.removeToken && editing?.secret_presence.bearer_token)
      secrets.bearer_token = null;
  } else if (
    editing &&
    editing.secret_presence.bearer_token &&
    !(http && d.signIn === 'bearer')
  ) {
    // the mode moved off a stored token; say so rather than leave it behind
    secrets.bearer_token = null;
  }
  // public header / env maps: changes only; a name that moved to a secret row
  // is left to the daemon, which drops the public entry of the same name
  const publicChanges = (
    rows: SourceRow[],
    base: Record<string, ValueSource>,
    nowSecret: Set<string>,
  ): Record<string, ValueSource | null> => {
    const changes: Record<string, ValueSource | null> = {};
    const keptPublic = new Set<string>();
    for (const row of rows)
      if (row.kept !== 'secret') keptPublic.add(row.name.trim().toLowerCase());
    // a public entry whose name is now a secret row is dropped by the daemon
    // when the secret lands; say nothing about it here
    for (const name of Object.keys(base)) {
      const key = name.toLowerCase();
      if (!keptPublic.has(key) && !nowSecret.has(key)) changes[name] = null;
    }
    for (const row of rows) {
      const name = row.name.trim();
      if (row.kept === 'secret') continue;
      const ref: ValueSource =
        row.kept === 'env'
          ? { source: 'env', value: row.value }
          : { source: 'literal', value: row.value };
      const before = base[name];
      if (!before || before.source !== ref.source || before.value !== ref.value)
        changes[name] = ref;
    }
    return changes;
  };
  // the secret sink: typed values store or replace; a stored secret whose row
  // is gone, or turned public, is removed
  const secretChanges = (
    rows: SourceRow[],
    storedNames: string[],
    sink: Record<string, string | null>,
  ): Set<string> => {
    const seenSecret = new Set<string>();
    const publicNow = new Set<string>();
    for (const row of rows) {
      const name = row.name.trim().toLowerCase();
      if (!name) continue;
      if (row.kept === 'secret') {
        seenSecret.add(name);
        if (row.value) sink[row.name.trim()] = row.value;
      } else publicNow.add(name);
    }
    const moved = new Set<string>();
    for (const name of storedNames)
      if (!seenSecret.has(name.toLowerCase())) {
        sink[name] = null;
        if (publicNow.has(name.toLowerCase())) moved.add(name.toLowerCase());
      }
    return moved;
  };
  let headers: Record<string, ValueSource | null> | undefined;
  let environment: Record<string, ValueSource | null> | undefined;
  const secretHeaders: Record<string, string | null> = {};
  const secretEnv: Record<string, string | null> = {};
  const nowSecret = (rows: SourceRow[]) => {
    const names = new Set<string>();
    for (const row of rows)
      if (row.kept === 'secret' && row.name.trim())
        names.add(row.name.trim().toLowerCase());
    return names;
  };
  if (http) {
    secretChanges(
      d.headers,
      editing?.secret_presence.headers ?? [],
      secretHeaders,
    );
    headers = publicChanges(
      d.headers,
      editing?.headers ?? {},
      nowSecret(d.headers),
    );
  } else if (!socket) {
    secretChanges(
      d.environment,
      editing?.secret_presence.environment ?? [],
      secretEnv,
    );
    environment = publicChanges(
      d.environment,
      editing?.environment ?? {},
      nowSecret(d.environment),
    );
  }
  if (Object.keys(secretHeaders).length) secrets.headers = secretHeaders;
  if (Object.keys(secretEnv).length) secrets.environment = secretEnv;
  // own OAuth client: only while the form offers it (http, oauth); a value
  // typed before switching away is hidden, so it is not sent either
  if (d.forgetClient && d.clientStored) secrets.oauth_client = null;
  else if (http && d.signIn === 'oauth' && d.clientId.trim())
    secrets.oauth_client = {
      client_id: d.clientId.trim(),
      ...(d.clientSecret ? { client_secret: d.clientSecret } : {}),
      ...(d.clientIssuer.trim() ? { issuer: d.clientIssuer.trim() } : {}),
    };
  const patch: McpDefinitionPatch = {
    enabled: editing?.enabled ?? true,
    transport: d.transport,
    socket: socket ? d.socket.trim() : null,
    channel: d.channel,
    url: http ? d.url.trim() : null,
    command: http || socket ? null : (argv[0] ?? null),
    arguments: http || socket ? [] : argv.slice(1),
    cwd: http || socket ? null : d.cwd.trim() || null,
    bearer_token_env_var:
      http && d.signIn === 'bearer-env' ? d.envVariable.trim() : null,
    oauth: !(http && d.signIn === 'none'),
    headers: http ? headers : null,
    environment: http || socket ? null : environment,
    enabled_tools: d.tools === 'only' ? toolList(d.toolList) : null,
    disabled_tools: d.tools === 'except' ? toolList(d.toolList) : [],
    ...timeout(
      'startup_timeout_ms',
      d.startupSeconds,
      editing?.startup_timeout_ms,
      DEFAULT_STARTUP_MS,
    ),
    ...timeout(
      'call_timeout_ms',
      d.callSeconds,
      editing?.call_timeout_ms,
      DEFAULT_CALL_MS,
    ),
    ...ceiling(d.maxCallSeconds, editing?.max_call_timeout_ms),
    ...pin(d, http, editing),
  };
  if (Object.keys(secrets).length) patch.secrets = secrets;
  // the saved sign-in belongs to the old address, or OAuth was turned off;
  // sign out so stale tokens do not stay behind
  if (
    editing &&
    http &&
    editing.auth.state === 'signed_in' &&
    ((editing.url ?? '') !== d.url.trim() ||
      (editing.oauth && d.signIn === 'none'))
  )
    patch.secrets = { ...patch.secrets, oauth: null };
  return patch;
}

/**
 * The pinned protocol version's contribution to the patch: nothing while it
 * is unchanged, so saving a server never writes one it did not have. A pin
 * only matters to an OAuth sign-in, so leaving OAuth removes it.
 */
function pin(
  d: Draft,
  http: boolean,
  editing: McpServer | undefined,
): { protocol_version?: '2025-03-26' | '2024-11-05' | null } {
  const chosen = http && d.signIn === 'oauth' ? d.protocolVersion : '';
  if (chosen === (editing?.protocol_version ?? '')) return {};
  return { protocol_version: chosen || null };
}

/**
 * A timeout field's contribution to the patch. Untouched (still the stored
 * value as the form shows it, in whole seconds) sends nothing, so a stored
 * 1500 ms is not rewritten as 2000. Cleared on an edit restores the default
 * the placeholder shows; cleared on an add leaves the daemon's default.
 */
function timeout(
  key: 'startup_timeout_ms' | 'call_timeout_ms',
  raw: string,
  current: number | undefined,
  fallback: number,
): Partial<Record<typeof key, number>> {
  const text = raw.trim();
  if (!text)
    return current !== undefined && current !== fallback
      ? { [key]: fallback }
      : {};
  if (current !== undefined && text === String(Math.round(current / 1000)))
    return {};
  return { [key]: Number(text) * 1000 };
}

/**
 * The ceiling's contribution to the patch. A server without its own keeps
 * none, so untouched or empty sends nothing; clearing a stored one sends
 * null, which leaves the default hour the placeholder shows.
 */
function ceiling(
  raw: string,
  current: number | null | undefined,
): { max_call_timeout_ms?: number | null } {
  const text = raw.trim();
  if (!text) return current != null ? { max_call_timeout_ms: null } : {};
  if (current != null && text === String(Math.round(current / 1000))) return {};
  return { max_call_timeout_ms: Number(text) * 1000 };
}

/**
 * The longest a call may run cannot be shorter than how long it may wait
 * without an answer or progress; an empty field means its default.
 */
function shorterThanCall(d: Draft): string | undefined {
  const call = Number(d.callSeconds.trim() || DEFAULT_CALL_MS / 1000);
  const longest = Number(d.maxCallSeconds.trim() || DEFAULT_MAX_CALL_MS / 1000);
  return longest < call ? 'At least the idle call timeout' : undefined;
}

/** Deep-equal with `auth` removed: the 412 policy compares this. */
export function sameDefinition(a: McpServer, b: McpServer): boolean {
  const strip = (s: McpServer) => {
    const { auth: _auth, name: _name, ...rest } = s;
    return stable(rest);
  };
  return JSON.stringify(strip(a)) === JSON.stringify(strip(b));
}

function stable(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(stable);
  if (value && typeof value === 'object') {
    return Object.fromEntries(
      Object.entries(value as Record<string, unknown>)
        .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
        .map(([key, item]) => [key, stable(item)]),
    );
  }
  return value;
}
