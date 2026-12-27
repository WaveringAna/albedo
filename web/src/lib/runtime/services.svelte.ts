import { listGlobalExtensions, observeSettingsRevisions } from '../api';
import { onApiReconnect, sessionTarget } from '../api/transport';
import { mesh } from '../pairing/mesh.svelte';

// HTTP services follow the daemon's global selection, including when a session
// overrides its own tool bindings. One inventory per home serves its windows.
let inventory = $state.raw<ReadonlyMap<string, boolean>>(new Map());

export function serviceEnabled(
  id: string,
  sessionId = '',
): boolean | undefined {
  const { machine } = sessionTarget(sessionId);
  if (machine) return mesh.peers.get(machine)?.services.has(id);
  return inventory.get(id);
}

export function watchServices(): () => void {
  let reading: AbortController | undefined;
  let timer: ReturnType<typeof setTimeout>;
  const refresh = async (reset = false) => {
    clearTimeout(timer);
    reading?.abort();
    if (reset) inventory = new Map();
    const request = (reading = new AbortController());
    let delay = 60_000;
    try {
      const found = await listGlobalExtensions(request.signal);
      if (request.signal.aborted) return;
      inventory = new Map(
        found.map((item) => [item.id, item.enabled && !item.quarantined]),
      );
    } catch {
      // A failed read says nothing about which services are installed.
      delay = 5_000;
    }
    if (!request.signal.aborted) timer = setTimeout(poll, delay);
  };
  function poll() {
    if (document.hidden) return;
    void refresh();
  }
  const stopChanges = observeSettingsRevisions((group) => {
    if (group === 'extensions') void refresh();
  });
  const stopReconnect = onApiReconnect(() => void refresh(true));
  document.addEventListener('visibilitychange', poll);
  void refresh();
  return () => {
    stopChanges();
    stopReconnect();
    document.removeEventListener('visibilitychange', poll);
    reading?.abort();
    clearTimeout(timer);
    inventory = new Map();
  };
}
