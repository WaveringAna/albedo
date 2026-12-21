import type { Account, ProviderSettings, ProviderSettingsPatch } from '../api';
import { providerLabel, services, type Profile } from './providers';

// The accounts page shows rotation per service (one ordered list and one
// mode), while the daemon keeps it per profile. These are the rules for
// reading a service's rotation off its profiles and writing it back to them
// (the accounts spec, "How clients map service rotation onto profiles"),
// kept pure so they can be checked without a daemon.

export type Rotation = Profile['rotation'];

export const rotationModes: { id: Rotation; label: string; detail: string }[] =
  [
    {
      id: 'failover',
      label: 'One at a time',
      detail: "Use #1; move down the list when it's limited",
    },
    {
      id: 'spread',
      label: 'Spread evenly',
      detail:
        'Each new session or agent starts on the next account and stays there',
    },
    {
      id: 'first',
      label: 'Only #1',
      detail: "Never switch; wait when it's limited",
    },
  ];

/** What a sign-in service is called: the main three by the table, others by extension. */
export const serviceLabel = (extension: string) =>
  services.find((service) => service.extension === extension)?.label ??
  providerLabel(extension);

/** A service's sign-in accounts, in auth order. Keys and tool sign-ins are elsewhere. */
export const signIns = (extension: string, accounts: Account[]) =>
  accounts.filter(
    (account) => account.provider === extension && account.kind === 'model',
  );

const ofExtension = (extension: string, settings: ProviderSettings) =>
  Object.keys(settings.profiles)
    .filter((name) => settings.profiles[name].extension === extension)
    .sort();

/**
 * The profile a service's order and mode are read from: the default profile
 * when it is this service's, else the first (by name) that rotates, else the
 * first.
 */
export function leadProfile(
  extension: string,
  settings: ProviderSettings,
): string | null {
  const names = ofExtension(extension, settings);
  const preferred = settings.default_profile;
  if (preferred && names.includes(preferred)) return preferred;
  return (
    names.find((name) => settings.profiles[name].account_ids?.length) ??
    names[0] ??
    null
  );
}

/** A service's accounts in the order it uses them, and how it rotates. */
export function serviceRotation(
  extension: string,
  settings: ProviderSettings,
  accounts: Account[],
): { order: Account[]; mode: Rotation } {
  const own = signIns(extension, accounts);
  const name = leadProfile(extension, settings);
  const lead = name ? settings.profiles[name] : null;
  const listed = lead?.account_ids?.length
    ? lead.account_ids
    : lead?.account_id
      ? [lead.account_id]
      : [];
  const first = listed
    .map((id) => own.find((account) => account.id === id))
    .filter((account): account is Account => !!account);
  const order = [
    ...first,
    ...own.filter((account) => !first.includes(account)),
  ];
  // Without a list a profile uses one account and never switches: Only #1.
  const mode: Rotation = lead?.account_ids?.length
    ? lead.rotation
    : own.length > 1 && lead
      ? 'first'
      : 'failover';
  return { order, mode };
}

/**
 * Whether a profile follows its service's rotation. A pin (`account_id`) is
 * an Advanced override, and a profile answering with the key saved on it is
 * not using the service's sign-ins; both are left alone.
 */
export const follows = (profile: Profile) =>
  !profile.account_id && !(profile.has_key && !profile.account_ids?.length);

/** One patch that gives every following profile of the service this order and mode. */
export function rotationPatch(
  extension: string,
  settings: ProviderSettings,
  order: string[],
  mode: Rotation,
): ProviderSettingsPatch {
  const profiles: NonNullable<ProviderSettingsPatch['profiles']> = {};
  for (const name of ofExtension(extension, settings))
    if (follows(settings.profiles[name]))
      profiles[name] = order.length
        ? { account_ids: order, rotation: mode, account_id: null }
        : { account_ids: null, account_id: null };
  return Object.keys(profiles).length ? { profiles } : {};
}

/** `ids` with `id` moved `by` places, or unchanged when it cannot move. */
export function moved(ids: string[], id: string, by: number): string[] {
  const at = ids.indexOf(id),
    to = at + by;
  if (at < 0 || to < 0 || to >= ids.length) return ids;
  const next = [...ids];
  next.splice(at, 1);
  next.splice(to, 0, id);
  return next;
}

/** When an account's recorded limit ends, if it is still ahead. */
export function limitEnds(account: Account, now: number): Date | null {
  if (!account.limited_until) return null;
  const until = new Date(account.limited_until);
  return Number.isNaN(until.getTime()) || until.getTime() <= now ? null : until;
}

/** A time of day, with the date only when it is not today. */
export function clock(when: Date, now: number): string {
  const today = when.toDateString() === new Date(now).toDateString();
  return when.toLocaleString(
    [],
    today
      ? { hour: 'numeric', minute: '2-digit' }
      : { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' },
  );
}

export function keyExpiry(
  account: Account,
  now: number,
): { at: Date; expired: boolean; relative: string; exact: string } | null {
  if (!account.expires_at) return null;
  const at = new Date(account.expires_at);
  if (Number.isNaN(at.getTime())) return null;
  const expired = at.getTime() <= now;
  return {
    at,
    expired,
    relative: expired ? 'key expired' : `key expires ${ahead(at, now)}`,
    exact: at.toLocaleString([], { dateStyle: 'medium', timeStyle: 'short' }),
  };
}

function ahead(at: Date, now: number): string {
  const minutes = Math.floor((at.getTime() - now) / 60_000);
  const words = new Intl.RelativeTimeFormat([], { numeric: 'always' });
  if (minutes >= 1440) return words.format(Math.floor(minutes / 1440), 'day');
  if (minutes >= 60) return words.format(Math.floor(minutes / 60), 'hour');
  if (minutes >= 1) return words.format(minutes, 'minute');
  return 'in under a minute';
}

export type Status =
  | { kind: 'ready'; text: string }
  | { kind: 'limited'; text: string; until: Date }
  | { kind: 'sign-in'; text: string };

export function status(account: Account, now: number): Status {
  if (account.needs_sign_in) return { kind: 'sign-in', text: 'needs sign-in' };
  if (keyExpiry(account, now)?.expired)
    return { kind: 'sign-in', text: 'key expired' };
  const until = limitEnds(account, now);
  if (until)
    return {
      kind: 'limited',
      text: `limited until ${clock(until, now)}`,
      until,
    };
  return { kind: 'ready', text: 'ready' };
}

/**
 * When none of a service's accounts can answer and at least one is waiting
 * out a limit: when the first comes back. Null while one is ready.
 */
export function allLimited(accounts: Account[], now: number): Date | null {
  if (!accounts.length) return null;
  let first: Date | null = null;
  for (const account of accounts) {
    const state = status(account, now);
    if (state.kind === 'ready') return null;
    if (state.kind === 'limited' && (!first || state.until < first))
      first = state.until;
  }
  return first;
}

const keyHosts: [RegExp, string][] = [
  [/openrouter\.ai$/, 'OpenRouter'],
  [/ollama\.com$/, 'Ollama Cloud'],
  [/aliyuncs\.com$/, 'Alibaba'],
  [/(^|\.)openai\.com$/, 'OpenAI'],
  [/(^|\.)anthropic\.com$/, 'Anthropic'],
];

/** What a key's models come from: its plan, its endpoint's service, or its provider. */
export function keyName(account: Account): string {
  if (account.plan) return account.plan;
  if (
    account.endpoint &&
    (account.provider === 'openai' || account.provider === 'anthropic-api')
  )
    try {
      const host = new URL(account.endpoint).host;
      return keyHosts.find(([pattern]) => pattern.test(host))?.[1] ?? host;
    } catch {
      /* not a URL: name the provider */
    }
  return providerLabel(account.provider);
}

/** What signing an account out does, in the confirmation's words. */
export function signOutConsequence(
  account: Account,
  accounts: Account[],
): string {
  if (account.kind === 'key') {
    const name = keyName(account);
    return `Models from ${name} stop until you add another ${name} key.`;
  }
  const service = serviceLabel(account.provider);
  const rest = signIns(account.provider, accounts).filter(
    (other) => other.id !== account.id,
  );
  const kept = services.find(
    (entry) => entry.extension === account.provider,
  )?.kept;
  return rest.length
    ? `${service} keeps running on ${rest.map((other) => other.label).join(', ')}.`
    : `${service} models stop working and its setup is removed. Sessions keep their history.${kept ? ` ${kept}` : ''}`;
}
