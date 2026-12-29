import type { components } from '../api.gen';
import { forgetWorkspace } from '../workspace/cache';

// IndexedDB structured-clones the non-extractable key. The pairing records in
// Web Storage hold only public signer IDs and pending invitation metadata.
type Signer = {
  host: string;
  key: CryptoKey;
  /** A relay move whose outcome this browser does not know yet. */
  moving?: StagedMove;
  directory?: PairedDirectory;
};

export type PairedDirectory = components['schemas']['MeshMachines'];
type Machine = PairedDirectory['self'];

function validId(id: unknown): id is string {
  return typeof id === 'string' && /^[a-f0-9]{64}$/.test(id);
}

function validMachine(machine: Machine) {
  if (!validId(machine?.id) || typeof machine.name !== 'string') return false;
  return /^[A-Za-z0-9][A-Za-z0-9_-]{0,62}$/.test(machine.name);
}

function validRelay(relay: unknown) {
  if (typeof relay !== 'string' || relay.length > 512) return false;
  try {
    const url = new URL(relay);
    return url.protocol === 'https:' && `${url.origin}/` === relay;
  } catch {
    return false;
  }
}

/** Check both the primary's response and the copy saved with this signer. */
export function pairedDirectory(value: unknown): PairedDirectory | undefined {
  const index = value as PairedDirectory | undefined;
  if (!index || !validMachine(index.self)) return;
  const { mesh, self, peers } = index;
  if (!Array.isArray(peers) || peers.length > 32) return;
  if (mesh !== '' && !validId(mesh)) return;
  if (!mesh && peers.length) return;
  const ids = new Set([self.id]);
  for (const peer of peers) {
    if (!validMachine(peer) || typeof peer.online !== 'boolean') return;
    if (ids.has(peer.id)) return;
    ids.add(peer.id);
    if (peer.endpoint === undefined && peer.relay === undefined) continue;
    if (!validId(peer.endpoint) || !validRelay(peer.relay)) return;
  }
  return index;
}

/** A relay move kept beside the saved relay until its outcome is known. */
export type StagedMove = { relay: string; move: string };

export const pairingKey = 'albedo.iroh.signer';
export const pendingPairingKey = 'albedo.iroh.signer.pending';
const storeName = 'signers';

async function database(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    const request = indexedDB.open('albedo.pairing', 1);
    request.onupgradeneeded = () => request.result.createObjectStore(storeName);
    request.onerror = () => reject(request.error);
    request.onsuccess = () => resolve(request.result);
  });
}

async function transaction<T>(
  mode: IDBTransactionMode,
  request: (store: IDBObjectStore) => IDBRequest<T>,
): Promise<T> {
  const db = await database();
  try {
    return await new Promise((resolve, reject) => {
      const write = db.transaction(storeName, mode);
      const result = request(write.objectStore(storeName));
      write.onabort = () => reject(write.error);
      write.oncomplete = () => resolve(result.result);
    });
  } finally {
    db.close();
  }
}

// Call under the pairing lock. The previous active key stays available until
// the new pairing is committed.
export async function prepareSigner(host: string): Promise<string> {
  const pair = await crypto.subtle.generateKey('Ed25519', false, [
    'sign',
    'verify',
  ]);
  const publicKey = new Uint8Array(
    await crypto.subtle.exportKey('raw', pair.publicKey),
  );
  const id = Array.from(publicKey, (byte) =>
    byte.toString(16).padStart(2, '0'),
  ).join('');
  await transaction('readwrite', (store) =>
    store.put({ host, key: pair.privateKey } satisfies Signer, id),
  );
  return id;
}

export async function readSigner(id: string) {
  const signer: Signer | undefined = validId(id)
    ? await transaction('readonly', (store) => store.get(id))
    : undefined;
  if (
    !signer ||
    signer.key.type !== 'private' ||
    signer.key.extractable ||
    signer.key.algorithm.name !== 'Ed25519'
  ) {
    throw Object.assign(
      new Error('The signing key is missing from this browser profile.'),
      {
        name: 'IrohCredentialInvalid',
      },
    );
  }
  return {
    host: signer.host,
    moving: signer.moving,
    directory: pairedDirectory(signer.directory),
    sign: async (message: Uint8Array<ArrayBuffer>) =>
      new Uint8Array(await crypto.subtle.sign('Ed25519', signer.key, message)),
  };
}

/** `host`, the saved pairing's JSON, pointed at `relay`. */
export function hostOn(host: string, relay: string): string {
  return JSON.stringify({ ...JSON.parse(host), relay });
}

/** Changes the saved pairing `id` under the pairing lock. */
async function updateSigner(id: string, change: (signer: Signer) => Signer) {
  await navigator.locks.request(pairingKey, async () => {
    await transaction('readwrite', (store) => {
      const read = store.get(id);
      read.onsuccess = () => {
        if (read.result) store.put(change(read.result), id);
      };
      return read;
    });
  });
}

/** Replace the last directory received over the primary connection. */
export async function savePairedDirectory(
  id: string,
  directory: PairedDirectory | undefined,
) {
  await updateSigner(id, (signer) => ({ ...signer, directory }));
}

/**
 * Keeps `move` beside the saved relay of pairing `id`. The saved relay stays
 * the one this browser connects through until the computer confirms the
 * move, and a reconnect can still find the computer through the new relay
 * when that answer was lost.
 */
export async function stageSignerRelay(id: string, move: StagedMove) {
  await updateSigner(id, (signer) => ({ ...signer, moving: move }));
}

/**
 * Ends the staged move of pairing `id`. When the computer confirmed it,
 * `moved` points the saved pairing at the new relay and keeps its key: the
 * grant and the computer ID survive the move. Otherwise the saved relay
 * stays. A different move staged since is left alone.
 */
export async function settleSignerRelay(
  id: string,
  move: StagedMove,
  moved: boolean,
) {
  await updateSigner(id, (signer) => {
    if (signer.moving?.move !== move.move) return signer;
    return {
      ...signer,
      host: moved ? hostOn(signer.host, move.relay) : signer.host,
      moving: undefined,
    };
  });
}

export async function retainSigners(active: string | null) {
  const keys = await transaction('readonly', (store) => store.getAllKeys());
  for (const key of keys) {
    if (key !== active)
      await transaction('readwrite', (store) => store.delete(key));
  }
}

/** Removes this browser's saved connection and key. `reload` restarts the page. */
export async function forgetPairing(
  expected = localStorage.getItem(pairingKey),
  reload = true,
) {
  await navigator.locks.request(pairingKey, async () => {
    if (localStorage.getItem(pairingKey) === expected) {
      forgetWorkspace();
      await retainSigners(null);
      localStorage.removeItem(pairingKey);
      localStorage.removeItem(pendingPairingKey);
    }
    // The paired page closes the connection on pagehide.
    if (reload) location.reload();
  });
}
