import type { components } from '../api.gen';
import {
  apiClient,
  apiHome,
  type ApiHome,
  atHome,
  sessionTarget,
  observeSettingsRevisions,
  onCatalogInvalidated,
  unwrap,
  type Page,
} from './client';
import type { PromptSet, SessionConfigPatch } from './sessions';

/** A provider profile: an account and endpoint, with the model and effort a new session starts on. */
export type Profile = Pick<
  components['schemas']['ProviderProfile'],
  'extension' | 'endpoint' | 'model' | 'effort'
> & { id: string };

const CATALOG_TTL_MS = 10_000;
let providersRevision = '';
type ProfilesResult = { fallback: string | null; profiles: Profile[] };
type Entry<T> = { value: T; at: number };

class Catalog {
  profiles?: Entry<ProfilesResult>;
  loading?: Promise<ProfilesResult>;
  models = new Map<string, Entry<Model[]>>();
  pending = new Map<string, Promise<Model[]>>();
}

// An invalidated or forgotten home's late responses only populate the old cache.
let catalogs = new WeakMap<ApiHome, Catalog>();

export function clearCatalog(machine: string) {
  catalogs.delete(apiHome(machine));
}

function catalogFor(machine: string) {
  const home = apiHome(machine);
  let catalog = catalogs.get(home);
  if (!catalog) {
    catalog = new Catalog();
    catalogs.set(home, catalog);
  }
  return catalog;
}

onCatalogInvalidated(() => {
  catalogs = new WeakMap();
});
observeSettingsRevisions((group, etag) => {
  if (group === 'providers' && etag !== providersRevision) {
    providersRevision = etag;
    clearCatalog('');
  }
});

function modelCacheKey(profile: string, session: string, initial: boolean) {
  return JSON.stringify([profile, session, initial]);
}

/** Last read profile list when already fetched, for painting pickers without a spinner. */
export function peekProfiles(machine = ''): ProfilesResult | null {
  return catalogFor(machine).profiles?.value ?? null;
}

/** Last read model catalogue for `profile` when already fetched. */
export function peekModels(
  profile: string,
  sessionId?: string,
  initial = false,
): Model[] | null {
  const { machine, id } = sessionTarget(sessionId ?? '');
  const key = modelCacheKey(profile, id, initial);
  return catalogFor(machine).models.get(key)?.value ?? null;
}

/** The profiles that can run a session. */
export function profiles(machine = ''): Promise<ProfilesResult> {
  const catalog = catalogFor(machine);
  const cached = catalog.profiles;
  if (cached && Date.now() - cached.at < CATALOG_TTL_MS)
    return Promise.resolve(cached.value);
  return (catalog.loading ??= loadProfiles(machine)
    .then((value) => {
      catalog.profiles = { value, at: Date.now() };
      return value;
    })
    .finally(() => {
      catalog.loading = undefined;
    }));
}

function loadProfiles(machine: string) {
  return apiClient
    .GET('/settings/providers', atHome(machine))
    .then(unwrap)
    .then((providers) => {
      const list = Object.entries(providers.profiles)
        .filter(([, profile]) => profile.chat !== false)
        .map(([id, profile]) => ({ ...profile, id }));
      const result: ProfilesResult = {
        fallback: providers.default_profile,
        profiles: list.sort((a, b) => a.id.localeCompare(b.id)),
      };
      return result;
    });
}

export type Model = components['schemas']['Model'];

/** A profile's whole catalogue, every page of it. */
export function models(
  profile: string,
  sessionId?: string,
  initial = false,
): Promise<Model[]> {
  const { machine, id } = sessionTarget(sessionId ?? '');
  const catalog = catalogFor(machine);
  const key = modelCacheKey(profile, id, initial);
  const cached = catalog.models.get(key);
  if (cached && Date.now() - cached.at < CATALOG_TTL_MS)
    return Promise.resolve(cached.value);
  const pending = catalog.pending.get(key);
  if (pending) return pending;
  const load = (async () => {
    const items: Model[] = [];
    let next: string | null = null;
    do {
      const page = unwrap(
        await apiClient.GET('/models', {
          ...atHome(machine),
          params: {
            query: {
              provider_profile: profile,
              ...(id ? { session: id } : {}),
              ...(initial ? { initial: 'true' as const } : {}),
              ...(next ? { next } : {}),
            },
          },
        }),
      ) as Page<Model>;
      items.push(...page.items);
      next = page.next;
    } while (next);
    // Each new session has its own access check, even with the same profile.
    catalog.models.delete(key);
    if (catalog.models.size >= 128)
      catalog.models.delete(catalog.models.keys().next().value!);
    catalog.models.set(key, { value: items, at: Date.now() });
    return items;
  })().finally(() => {
    catalog.pending.delete(key);
  });
  catalog.pending.set(key, load);
  return load;
}

/**
 * Reads the catalogue of every listed profile, handing over each as its own
 * provider answers. A dead endpoint takes seconds to give up, so there is
 * nothing to await here: one provider must never hold back the others. The
 * lint refuses any other loop over `models`.
 */
export function eachCatalogue(
  listed: readonly Pick<Profile, 'id'>[],
  request: { sessionId?: string; initial?: boolean },
  settled: (
    profile: string,
    answer: { items: Model[]; error: Error | null },
  ) => void,
): void {
  for (const { id } of listed)
    models(id, request.sessionId, request.initial).then(
      (items) => settled(id, { items, error: null }),
      (error) =>
        settled(id, {
          items: [],
          error: error instanceof Error ? error : new Error(String(error)),
        }),
    );
}

/** The models an extension offers before any profile uses it, as the TUI's new-profile flow lists them. */
export async function providerModels(
  extension: string,
  endpoint?: string,
): Promise<Model[]> {
  const items: Model[] = [];
  let next: string | null = null;
  do {
    const page = unwrap(
      await apiClient.GET('/models', {
        params: {
          query: {
            provider: extension,
            ...(endpoint ? { endpoint } : {}),
            ...(next ? { next } : {}),
          },
        },
      }),
    ) as Page<Model>;
    items.push(...page.items);
    next = page.next;
  } while (next);
  return items;
}

export type Persona = components['schemas']['PersonaMetadata'];
export type PersonaCompaction =
  components['schemas']['PersonaCompactionPolicy'];
export type PersonaDetail = components['schemas']['PersonaDefinition'];
export type PersonaWrite = components['schemas']['PersonaWrite'];
export type PersonaReloadResult = components['schemas']['PersonaReloadResult'];

/** Bind a loaded catalog definition to an immutable, generic prompt value. */
export function promptsForPersona(persona: PersonaDetail): PromptSet {
  return {
    system: persona.instructions.trim() ? persona.instructions : null,
    compaction: persona.compaction ?? null,
    sources: [
      {
        name: persona.name,
        path: persona.source,
        workspace: persona.workspace,
        id: persona.id,
        revision: persona.revision,
      },
    ],
  };
}

/** Map opt-in catalog defaults without guessing a profile for legacy model IDs. */
export function defaultsForPersona(
  persona: Pick<PersonaDetail, 'model' | 'effort'>,
): Pick<SessionConfigPatch, 'provider_profile' | 'model' | 'effort'> {
  const defaults: Pick<
    SessionConfigPatch,
    'provider_profile' | 'model' | 'effort'
  > = {};
  if (persona.model) {
    const slash = persona.model.indexOf('/');
    if (slash > 0) {
      defaults.provider_profile = persona.model.slice(0, slash);
      defaults.model = persona.model.slice(slash + 1);
    } else {
      defaults.model = persona.model;
    }
  }
  if (persona.effort != null) defaults.effort = persona.effort;
  return defaults;
}

export async function personas(
  workspace: string,
  machine = '',
): Promise<Persona[]> {
  return unwrap(
    await apiClient.GET('/extensions/personas/items', {
      ...atHome(machine),
      params: { query: { workspace } },
    }),
  ).items;
}

export async function personaWithEtag(
  workspace: string,
  id: string,
  machine = '',
): Promise<{ value: PersonaDetail; etag: string }> {
  const result = await apiClient.GET(
    '/extensions/personas/items/{persona_id}',
    {
      ...atHome(machine),
      params: { path: { persona_id: id }, query: { workspace } },
    },
  );
  const value = unwrap(result);
  const etag = result.response.headers.get('etag');
  if (!etag) throw new Error('Persona response did not include an ETag');
  return { value, etag };
}

/** Replaces the revision `etag` names, or creates when there is none. */
function ifRevision(etag?: string) {
  return etag ? { 'If-Match': etag } : { 'If-None-Match': '*' as const };
}

export async function savePersona(
  workspace: string,
  id: string,
  payload: Omit<PersonaWrite, 'workspace'>,
  etag?: string,
): Promise<PersonaDetail> {
  return unwrap(
    await apiClient.PUT('/extensions/personas/items/{persona_id}', {
      params: { path: { persona_id: id }, header: ifRevision(etag) },
      body: { ...payload, workspace },
    }),
  );
}

export async function previewPersona(
  workspace: string,
  id: string,
  payload: Omit<PersonaWrite, 'workspace'>,
  etag?: string,
): Promise<components['schemas']['PersonaPreview']> {
  return unwrap(
    await apiClient.POST('/extensions/personas/items/{persona_id}/preview', {
      params: {
        path: { persona_id: id },
        header: etag ? { 'If-Match': etag } : {},
      },
      body: { ...payload, workspace },
    }),
  );
}

export async function reloadPersonas(
  workspace: string,
): Promise<PersonaReloadResult> {
  return unwrap(
    await apiClient.POST('/extensions/personas/reload', {
      body: { workspace },
    }),
  );
}

export async function importPersona(
  workspace: string,
  path: string,
  etag?: string,
): Promise<PersonaDetail> {
  return unwrap(
    await apiClient.POST('/extensions/personas/import', {
      params: { header: ifRevision(etag) },
      body: { workspace, path },
    }),
  );
}

export async function exportPersona(
  workspace: string,
  id: string,
): Promise<components['schemas']['PersonaExport']> {
  return unwrap(
    await apiClient.GET('/extensions/personas/items/{persona_id}/export', {
      params: { path: { persona_id: id }, query: { workspace } },
    }),
  );
}

export async function archivePersona(
  workspace: string,
  id: string,
  etag: string,
): Promise<void> {
  unwrap(
    await apiClient.DELETE('/extensions/personas/items/{persona_id}', {
      params: {
        path: { persona_id: id },
        query: { workspace },
        header: { 'If-Match': etag },
      },
    }),
  );
}
