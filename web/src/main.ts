import { mount, type Component } from 'svelte';
import {
  carriedInvitation,
  carryInvitation,
  takeInvitation,
} from './lib/pairing/invitation';
import '@xyflow/svelte/dist/base.css';
import './app.css';
import { paired } from './lib/pairing/mode';
import { load, optional, showStartupError } from './lib/pairing/startup';

// Remove the one-time credential before loading the paired connection code.
if (paired) carryInvitation(takeInvitation());

// Missing a chat must never let a file drop navigate either app or popout away.
function keepFileDrop(event: DragEvent) {
  if (event.dataTransfer?.types.includes('Files')) event.preventDefault();
}
window.addEventListener('dragover', keepFileDrop);
window.addEventListener('drop', keepFileDrop);

const params = new URLSearchParams(location.search);
// The trace's listeners go first, to see what the ones below stop.
if (params.has('input-trace'))
  await optional(async () => {
    const { traceSecondaryClick } = await import('./lib/ui/menu-trace');
    traceSecondaryClick(
      new URL(import.meta.url).pathname.split('/').pop() ?? 'dev',
    );
  });

// Reserve Ctrl + secondary click in the app and its popouts. Some platforms
// request the menu after release, when Ctrl may already be up.
let ctrlRight = false;
window.addEventListener(
  'pointerdown',
  (event) => {
    ctrlRight = event.button === 2 && event.ctrlKey;
  },
  true,
);
window.addEventListener(
  'keydown',
  (event) => {
    if (event.key === 'ContextMenu' || event.key === 'F10') ctrlRight = false;
  },
  true,
);
window.addEventListener('blur', () => {
  ctrlRight = false;
});
window.addEventListener(
  'contextmenu',
  (event) => {
    if (event.button === 2 && (event.ctrlKey || ctrlRight)) {
      event.preventDefault();
      event.stopImmediatePropagation();
    }
    ctrlRight = false;
  },
  true,
);

// Startup, in order (lib/startup.ts holds the reload guard and error screen):
// 1. Resolve the artifact viewer, pairing gate, popout or workspace from
//    the address. No other screen is imported, so a
//    missing file for another route cannot stop this one.
// 2. Import that route's component and mount it. A failed import reloads the
//    tab once for a stale build; after that reload it shows the startup error,
//    whose button reloads again.
// 3. A paired page imports the workspace later, once the gate gives this tab
//    the connection (PairedApp.svelte). Its boards read and save browser
//    storage as soon as they load. That import follows the same rule, and the
//    guard set by its reload clears only when it loads, not when the gate does.
// A failed input trace (?input-trace) is skipped and never stops startup.
const target = document.getElementById('app')!;
const root = await (
  params.has('artifact') && carriedInvitation() === null
    ? load('app', () => import('./ArtifactPage.svelte')).then(
        (module) => module.default,
      )
    : paired
      ? load('gate', () => import('./PairedApp.svelte')).then(
          (module) => module.default,
        )
      : gatewayRoute()
).catch(() => undefined);
if (root) mount(root, { target });
else showStartupError(target);

async function gatewayRoute(): Promise<Component> {
  if (params.has('pop')) {
    const [{ popup }, { default: Popout }] = await load('app', () =>
      Promise.all([
        import('./lib/board/popouts.svelte'),
        import('./Popout.svelte'),
      ]),
    );
    // An address that names no pane opens the workspace, as it always has.
    if (popup) return Popout;
  }
  const { default: App } = await load('app', () => import('./App.svelte'));
  return App;
}
