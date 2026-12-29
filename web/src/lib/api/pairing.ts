import type { components } from '../api.gen';
import { apiClient, unwrap, wrapFetch, type Fetch } from './client';

export type PairedBrowser = components['schemas']['IrohBrowser'];
type PairingInvitation = components['schemas']['IrohInvitation'];

/**
 * The listing, with the validator `changePairingAddresses` sends back.
 * `fetch` sends it over another connection than the page's.
 */
export async function pairingSettings(signal?: AbortSignal, fetch?: Fetch) {
  const result = await apiClient.GET('/server/iroh/browsers', {
    headers: { 'X-Albedo-Pairing': '1' },
    signal,
    ...(fetch ? { fetch: wrapFetch(fetch) } : {}),
  });
  return {
    ...unwrap(result),
    etag: result.response.headers.get('etag') ?? '',
  };
}

export async function createPairingInvitation(
  name: string,
): Promise<PairingInvitation> {
  return unwrap(
    await apiClient.POST('/server/iroh/invitations', {
      headers: { 'X-Albedo-Pairing': '1' },
      body: name ? { name } : {},
    }),
  );
}

export async function changePairedBrowser(
  id: string,
  name?: string,
): Promise<void> {
  const headers = { 'X-Albedo-Pairing': '1' };
  if (name === undefined) {
    unwrap(
      await apiClient.DELETE('/server/iroh/browsers/{signer_id}', {
        params: { path: { signer_id: id } },
        headers,
      }),
    );
    return;
  }
  unwrap(
    await apiClient.PATCH('/server/iroh/browsers/{signer_id}', {
      params: { path: { signer_id: id } },
      headers,
      body: { name },
    }),
  );
}

/**
 * Saves the pairing addresses. Null restores an address's default. The daemon
 * refuses the change when the addresses no longer match `etag`.
 * Returns the addresses now in effect, with the validator for the next change.
 */
export async function changePairingAddresses(
  etag: string,
  change: components['schemas']['IrohAddressPatch'],
  fetch?: Fetch,
) {
  const result = await apiClient.PATCH('/server/iroh', {
    params: { header: { 'If-Match': etag } },
    headers: { 'X-Albedo-Pairing': '1' },
    body: change,
    ...(fetch ? { fetch: wrapFetch(fetch) } : {}),
  });
  return {
    ...unwrap(result),
    etag: result.response.headers.get('etag') ?? '',
  };
}

export type PairingMove = components['schemas']['IrohMove'];

/**
 * Asks to move the relay from a paired browser. The answer is a pending move
 * to confirm through the new relay, or the addresses when nothing moved.
 */
export async function preparePairingMove(
  etag: string,
  relay: string | null,
): Promise<PairingMove | components['schemas']['IrohAddresses']> {
  return unwrap(
    await apiClient.POST('/server/iroh/moves', {
      params: { header: { 'If-Match': etag } },
      headers: { 'X-Albedo-Pairing': '1' },
      body: { relay },
    }),
  );
}

/**
 * Confirms the staged relay move `move` and gives the answer's status. Only a
 * request sent with `fetch` over a connection through the new relay commits
 * it. The status decides the outcome, so the body is not read: a body that
 * never finishes must not hide a committed move.
 */
export async function confirmPairingMove(
  move: string,
  fetch: Fetch,
  signal?: AbortSignal,
): Promise<number> {
  const result = await apiClient.POST('/server/iroh/moves/{move}', {
    params: { path: { move } },
    headers: { 'X-Albedo-Pairing': '1' },
    fetch: wrapFetch(fetch),
    parseAs: 'stream',
    signal,
  });
  const body = unwrap(result);
  body?.cancel().catch(() => {});
  return result.response.status;
}

export async function disablePairing(): Promise<void> {
  unwrap(
    await apiClient.DELETE('/server/iroh', {
      headers: { 'X-Albedo-Pairing': '1' },
    }),
  );
}

export type Membership = components['schemas']['MeshMembership'];
export type MeshInvitation = components['schemas']['MeshInvitation'];
export type MeshJoin = components['schemas']['MeshJoin'];

export async function readMembership(
  signal?: AbortSignal,
): Promise<Membership> {
  return unwrap(
    await apiClient.GET('/server/mesh/membership', {
      headers: { 'X-Albedo-Pairing': '1' },
      signal,
    }),
  );
}

/** Creates a ticket. `name` names this computer the first time it links one. */
export async function inviteComputer(name?: string): Promise<MeshInvitation> {
  return unwrap(
    await apiClient.POST('/server/mesh/membership/invitations', {
      headers: { 'X-Albedo-Pairing': '1' },
      body: name ? { name } : {},
    }),
  );
}

export async function joinComputer(
  ticket: string,
  name?: string,
): Promise<MeshJoin> {
  return unwrap(
    await apiClient.POST('/server/mesh/membership/join', {
      headers: { 'X-Albedo-Pairing': '1' },
      body: name ? { ticket, name } : { ticket },
    }),
  );
}

export async function acceptComputer(code: string) {
  return unwrap(
    await apiClient.POST('/server/mesh/membership/accept', {
      headers: { 'X-Albedo-Pairing': '1' },
      body: { code },
    }),
  );
}

export async function removeComputer(id: string) {
  return unwrap(
    await apiClient.DELETE('/server/mesh/membership/machines/{machine_id}', {
      headers: { 'X-Albedo-Pairing': '1' },
      params: { path: { machine_id: id } },
    }),
  );
}
