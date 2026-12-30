import { apiHome, installApiTransport, pairHome } from '../api/transport';
import { IrohTransport } from './iroh-transport';
import { pairingKey, readSigner } from './pairing-key';

// The companion admits four connections per signer. Reserve room for the
// workspace and a relay move, even if many links open at once.
async function reserve(signer: string, machine: string, signal: AbortSignal) {
  for (const slot of [1, 2]) {
    const name = `albedo.artifact:${signer}:${machine}:${slot}`;
    const acquired = await new Promise<boolean>((resolve, reject) => {
      void navigator.locks
        .request(name, { ifAvailable: true }, (lock) => {
          resolve(!!lock);
          if (lock && !signal.aborted)
            return new Promise<void>((release) =>
              signal.addEventListener('abort', () => release(), { once: true }),
            );
        })
        .catch(reject);
    });
    if (acquired) return;
  }
  throw new Error('close another artifact tab on this computer and reload.');
}

/** Connects only to the owner. The URL cannot supply an endpoint or relay. */
export async function connectArtifact(machine: string, signal: AbortSignal) {
  const signer = localStorage.getItem(pairingKey);
  if (!signer) throw new Error('pair this browser with albedo first.');
  const { directory } = await readSigner(signer);
  const peer = directory?.peers.find((p) => p.id === machine);
  if (machine && (!peer?.endpoint || !peer.relay))
    throw new Error('open albedo to refresh this browser’s linked computers.');
  await reserve(signer, machine, signal);
  signal.throwIfAborted();
  const transport = new IrohTransport(signer);
  signal.addEventListener('abort', () => transport.close(), { once: true });
  installApiTransport(transport);
  await new Promise<void>((resolve, reject) => {
    const stop = apiHome(machine).onApiReconnect(() => {
      clearTimeout(timer);
      stop();
      resolve();
    });
    const timer = setTimeout(() => {
      stop();
      reject(new Error('could not connect to this computer.'));
    }, 15000);
    if (peer?.endpoint && peer.relay)
      pairHome(machine, peer.endpoint, peer.relay);
    else transport.retry();
  });
}
