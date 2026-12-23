import type { components } from '../api.gen';
import {
  apiClient,
  reportSettingsRevision,
  requestRaw,
  unwrap,
} from './client';

export type Artifact = components['schemas']['Artifact'];
export type ArtifactDetail = components['schemas']['ArtifactDetail'];
export type ArtifactVersion = components['schemas']['ArtifactVersion'];

/** Every artifact, newest change first; with `session`, only that session's. */
export async function listArtifacts(
  options: { session?: string; limit?: number; signal?: AbortSignal } = {},
): Promise<Artifact[]> {
  return unwrap(
    await apiClient.GET('/extensions/artifacts/items', {
      params: {
        query: {
          limit: options.limit ?? 200,
          ...(options.session ? { session: options.session } : {}),
        },
      },
      signal: options.signal,
    }),
  ).items;
}

/** One artifact with every version, newest first. */
export async function getArtifact(
  id: string,
  signal?: AbortSignal,
): Promise<ArtifactDetail> {
  return unwrap(
    await apiClient.GET('/extensions/artifacts/items/{artifact_id}', {
      params: { path: { artifact_id: id } },
      signal,
    }),
  );
}

/** Deletes an artifact and all its versions, from the gallery and for good. */
export async function deleteArtifact(id: string): Promise<void> {
  unwrap(
    await apiClient.DELETE('/extensions/artifacts/items/{artifact_id}', {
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
  validation: 'passed' | 'skipped' | 'not_applicable';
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
): Promise<SettingsRead<T>> {
  const { data, response } = await requestRaw<T>(
    'GET',
    `/settings/${encodeURIComponent(group)}`,
    { signal },
  );
  const etag = response.headers.get('etag') ?? '';
  reportSettingsRevision(group, etag);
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
): Promise<SettingsSaved<T>> {
  const { data: change } = await requestRaw<{
    resource: { etag: string; value: T };
    application?: {
      composition_changed?: boolean;
      validation?: 'passed' | 'skipped' | 'not_applicable';
      warnings?: { code: string; detail: string }[];
    };
  }>('PATCH', `/settings/${encodeURIComponent(group)}`, {
    headers: { 'if-match': etag },
    body: patch,
  });
  const warnings = (change.application?.warnings ?? []).map(
    (warning) => warning.detail || warning.code,
  );
  reportSettingsRevision(group, change.resource.etag);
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
) {
  if (!profile || !model) return;
  try {
    const { etag, value } =
      await readSettingsGroup<ProviderSettings>('providers');
    if (
      value.default_profile === profile &&
      value.profiles[profile]?.model === model
    )
      return;
    const patch: ProviderSettingsPatch = {
      default_profile: profile,
      profiles: { [profile]: { model } },
    };
    await patchSettingsGroup<ProviderSettings>('providers', etag, patch);
  } catch (error) {
    throw new Error(
      `This session switched, but new sessions keep their old model: ${String((error as Error).message ?? error)}`,
    );
  }
}

export type UsageDay = components['schemas']['UsageDay'];
export type UsageLine = components['schemas']['UsageLine'];
export type UsageScope = components['schemas']['UsageScope'];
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
