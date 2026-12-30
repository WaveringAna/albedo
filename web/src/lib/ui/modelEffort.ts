import { shortModelId } from './format';
import { prefs } from './prefs.svelte';

type ModelRef = { id: string; label?: string | null };

type ProfileRef = { id: string; extension: string; endpoint?: string | null };

/** Chat and Messages profiles can point at the same Albedo proxy. */
export function proxyProfiles(profiles: readonly ProfileRef[]) {
  const root = (p: ProfileRef) => p.endpoint?.replace(/(?:\/v1)?\/?$/, '');
  const endpoints = new Set(
    profiles.filter((p) => p.extension === 'albedo-proxy').map(root),
  );
  return new Set(
    profiles
      .filter(
        (p) =>
          p.extension === 'albedo-proxy' ||
          (p.endpoint && endpoints.has(root(p))),
      )
      .map((p) => p.id),
  );
}

export function hostPrefix(id: string, proxy: boolean) {
  return proxy ? id.slice(0, id.indexOf('/') + 1) : '';
}

/** Index a whole list once. A null owner means distinct IDs share this name. */
export function modelNameIndex(provider: readonly ModelRef[], proxy = false) {
  const owners = new Map<string, string | null>();
  for (const { id } of provider) {
    const short = hostPrefix(id, proxy) + shortModelId(id);
    if (!owners.has(short)) owners.set(short, id);
    else if (owners.get(short) !== id) owners.set(short, null);
  }
  return { owners, proxy };
}

export function modelName(
  model: ModelRef,
  provider?: readonly ModelRef[] | ReturnType<typeof modelNameIndex>,
): string {
  const index = provider && 'owners' in provider ? provider : undefined;
  const prefix = hostPrefix(model.id, index?.proxy ?? false);
  const label = model.label?.trim();
  if (prefs.modelNames !== 'ids' && label && label !== model.id)
    return nameCase(label.startsWith(prefix) ? label : prefix + label);
  const short = prefix + shortModelId(model.id);
  const shared =
    provider && 'owners' in provider
      ? provider.owners.has(short) && provider.owners.get(short) !== model.id
      : provider?.some(
          (other) => other.id !== model.id && shortModelId(other.id) === short,
        );
  const name = shared ? model.id : short;
  return prefs.modelNames === 'ids' ? name : nameCase(name);
}

export function effortName(level: string): string {
  if (prefs.modelNames === 'ids') return level;
  if (level === 'xhigh') return nameCase('Extra high');
  return nameCase(level.charAt(0).toUpperCase() + level.slice(1));
}

/** Words around names, like "Provider default", take the case the names do. */
export function nameCase(text: string): string {
  return prefs.modelNames === 'names' ? text : text.toLowerCase();
}

export function profileOverride(
  level: string | null | undefined,
): string | null {
  return level && level !== 'inherit' && level !== 'default' ? level : null;
}

/** Only real levels; retain a provider-default row when its level is unknown. */
export function effortChoices(
  levels: readonly string[],
  current: string | null,
  modelDefault?: string | null,
  profile?: string | null,
): string[] {
  const defaultLevel = effectiveEffort(
    current === 'default' ? 'default' : 'inherit',
    modelDefault,
    profile,
  );
  const choices = [...levels];
  if (defaultLevel && !choices.includes(defaultLevel))
    choices.push(defaultLevel);
  if (!defaultLevel) choices.unshift('inherit');
  if (
    current &&
    current !== 'inherit' &&
    current !== 'default' &&
    !choices.includes(current)
  )
    choices.push(current);
  return choices;
}

export function choiceForLevel(
  level: string,
  current: string | null,
  modelDefault?: string | null,
  profile?: string | null,
): string {
  const mode = current === 'default' ? 'default' : 'inherit';
  return level === 'inherit' ||
    level === effectiveEffort(mode, modelDefault, profile)
    ? mode
    : level;
}

/**
 * The choice a model row starts from: the carried one, unless the model lacks
 * the level it resolves to, which the daemon refuses. Then medium when the
 * model has it, else the model default.
 */
export function startingEffort(
  choice: string | null,
  efforts: readonly string[],
  modelDefault?: string | null,
  defaultSource?: string | null,
  profile?: string | null,
): string | null {
  const effective = effectiveEffort(choice, modelDefault, profile);
  const adapterDefault =
    defaultSource === 'albedo' &&
    (choice === 'default' ||
      (choice === 'inherit' && !profileOverride(profile)));
  if (!effective || efforts.includes(effective) || adapterDefault)
    return choice;
  return efforts.includes('medium') ? 'medium' : 'default';
}

export function effectiveEffort(
  choice: string | null,
  modelDefault: string | null | undefined,
  profile: string | null | undefined,
): string | null {
  if (choice === null) return null;
  if (choice === 'inherit')
    return profileOverride(profile) ?? modelDefault ?? null;
  return choice === 'default' ? (modelDefault ?? null) : choice;
}
