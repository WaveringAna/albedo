import type { components } from '../api.gen';
import {
  apiClient,
  atHome,
  reportSettingsRevision,
  requestRaw,
  sessionKey,
  sessionTarget,
  unwrap,
} from './client';

export type Artifact = components['schemas']['Artifact'];
export type ArtifactDetail = components['schemas']['ArtifactDetail'];

function onMachine<T extends Artifact>(machine: string, artifact: T): T {
  if (!machine) return artifact;
  return {
    ...artifact,
    id: sessionKey(machine, artifact.id),
    session_id: sessionKey(machine, artifact.session_id),
  };
}

/** Every artifact, newest change first; with `session`, only that session's. */
export async function listArtifacts(
  options: {
    machine?: string;
    session?: string;
    limit?: number;
    signal?: AbortSignal;
  } = {},
): Promise<Artifact[]> {
  const { machine: owner, id } = sessionTarget(options.session ?? '');
  const machine = options.machine ?? owner;
  if (owner && machine !== owner) throw new Error('Conflicting artifact homes');
  const page = unwrap(
    await apiClient.GET('/extensions/artifacts/items', {
      ...atHome(machine),
      params: {
        query: {
          limit: options.limit ?? 200,
          ...(id ? { session: id } : {}),
        },
      },
      signal: options.signal,
    }),
  );
  return page.items.map((artifact) => onMachine(machine, artifact));
}

/** One artifact with every version, newest first. */
export async function getArtifact(
  key: string,
  signal?: AbortSignal,
): Promise<ArtifactDetail> {
  const { machine, id } = sessionTarget(key);
  const detail = unwrap(
    await apiClient.GET('/extensions/artifacts/items/{artifact_id}', {
      ...atHome(machine),
      params: { path: { artifact_id: id } },
      signal,
    }),
  );
  if (detail.id !== id) throw new Error('Unexpected artifact id');
  if (typeof detail.key !== 'string' || !/^[\w-]+$/.test(detail.key))
    throw new Error('Invalid artifact key');
  return onMachine(machine, detail);
}

/** Waits up to 25 seconds for a version after the one in the tab. */
export async function waitForArtifact(artifact: Artifact, signal: AbortSignal) {
  const { machine, id } = sessionTarget(artifact.id);
  const { version } = artifact;
  return unwrap(
    await apiClient.GET(
      '/extensions/artifacts/frame/{frame}/{version}/.albedo/version',
      {
        ...atHome(machine),
        params: {
          path: { frame: `${id}.${artifact.key}`, version: String(version) },
          query: { after: version },
        },
        signal,
      },
    ),
  ).version;
}

/** Deletes an artifact and all its versions, from the gallery and for good. */
export async function deleteArtifact(key: string): Promise<void> {
  const { machine, id } = sessionTarget(key);
  unwrap(
    await apiClient.DELETE('/extensions/artifacts/items/{artifact_id}', {
      ...atHome(machine),
      params: { path: { artifact_id: id } },
    }),
  );
}

/**
 * Where one version's page is served: `albedo web`'s sandboxed frame route,
 * whose key is the capability (extensions/artifacts/README.md).
 */
export function frameUrl(
  artifact: Pick<Artifact, 'id' | 'key'>,
  version: number,
  entry: string,
): string {
  const path = entry.split('/').map(encodeURIComponent).join('/');
  return `/frame/${artifact.id}.${artifact.key}/${version}/${path}`;
}

/** The page's address that follows the newest version, reloading as it moves. */
export function latestFrameUrl(artifact: Pick<Artifact, 'id' | 'key'>): string {
  return `/frame/${artifact.id}.${artifact.key}/latest/`;
}

/** A global settings group as read: the validator `If-Match` needs, and the value. */
export type SettingsRead<T> = { etag: string; value: T };
export type SettingsSaved<T> = {
  etag: string;
  value: T;
  warnings: string[];
  /** Whether loaded sessions need a reload to apply the change. */
  compositionChanged: boolean;
  validation: components['schemas']['SettingsApplication']['validation'];
};
export type ProviderSettings = components['schemas']['ProviderSettings'];
export type ProviderSettingsPatch =
  components['schemas']['ProviderSettingsPatch'];
export type DeclaredSettings = components['schemas']['DeclaredSettings'];
export type DeclaredSettingsSection =
  components['schemas']['DeclaredSettingsSection'];
export type DeclaredSetting = components['schemas']['DeclaredSetting'];
export type DeclaredSettingsPatch =
  components['schemas']['DeclaredSettingsPatch'];

/** One global settings group with its validator. */
export async function readSettingsGroup<T>(
  group: string,
  signal?: AbortSignal,
  machine = '',
): Promise<SettingsRead<T>> {
  const { data, response } = await requestRaw<T>(
    'GET',
    `/settings/${encodeURIComponent(group)}`,
    { signal, machine },
  );
  const etag = response.headers.get('etag') ?? '';
  if (!machine) reportSettingsRevision(group, etag);
  return { etag, value: data };
}

/**
 * Changes a group against the validator it was read with. A 412 is thrown as
 * an ApiError; the caller decides, and nothing is retried with a newer one.
 */
export async function patchSettingsGroup<T>(
  group: string,
  etag: string,
  patch: unknown,
  machine = '',
): Promise<SettingsSaved<T>> {
  const { data: change } = await requestRaw<{
    resource: { etag: string; value: T };
    application?: components['schemas']['SettingsApplication'];
  }>('PATCH', `/settings/${encodeURIComponent(group)}`, {
    machine,
    headers: { 'if-match': etag },
    body: patch,
  });
  const warnings = (change.application?.warnings ?? []).map(
    (warning) => warning.detail || warning.code,
  );
  if (!machine) reportSettingsRevision(group, change.resource.etag);
  return {
    etag: change.resource.etag,
    value: change.resource.value,
    warnings,
    compositionChanged: change.application?.composition_changed ?? false,
    validation: change.application?.validation ?? 'not_applicable',
  };
}

/** Has new sessions start on the profile and model a session just switched to. */
export async function saveDefaultModel(
  profile: string | null,
  model: string | null,
  machine = '',
) {
  if (!profile || !model) return;
  try {
    const { etag, value } = await readSettingsGroup<ProviderSettings>(
      'providers',
      undefined,
      machine,
    );
    if (
      value.default_profile === profile &&
      value.profiles[profile]?.model === model
    )
      return;
    const patch: ProviderSettingsPatch = {
      default_profile: profile,
      profiles: { [profile]: { model } },
    };
    await patchSettingsGroup<ProviderSettings>(
      'providers',
      etag,
      patch,
      machine,
    );
  } catch (error) {
    throw new Error(
      `This session switched, but new sessions keep their old model: ${String((error as Error).message ?? error)}`,
    );
  }
}

export type UsageSummary = components['schemas']['UsageSummary'];

/**
 * What the provider calls used over `days` days of the client's own clock:
 * `offset` is the minutes the page's clock is ahead of UTC, which decides where
 * its days begin, and a scope narrows `days` and `lines` to one provider and
 * account. `account: ''` asks for the rows of a provider that has no account
 * pool, which is a different read from leaving the account out (every account
 * of that provider), so it is only sent beside the provider that names it.
 */
export async function getUsage(
  days: number,
  offset: number,
  signal?: AbortSignal,
  scope: { provider?: string; account?: string } = {},
): Promise<UsageSummary> {
  return unwrap(
    await apiClient.GET('/usage', {
      params: {
        query: {
          days,
          utc_offset_minutes: Math.round(offset),
          ...(scope.provider
            ? {
                provider: scope.provider,
                ...(scope.account !== undefined
                  ? { account: scope.account }
                  : {}),
              }
            : {}),
        },
      },
      signal,
    }),
  );
}

/** One limit as the daemon last read it: the provider's own reading, not one this page took. */
export type Quota = components['schemas']['QuotaObservation'];

/**
 * The latest reading of each limit the daemon polls. They belong to the
 * accounts themselves and are not narrowed by any usage filter, and a daemon
 * polling none sends none.
 */
export async function getLimits(signal?: AbortSignal): Promise<Quota[]> {
  return unwrap(await apiClient.GET('/usage/quota', { signal })).items;
}
