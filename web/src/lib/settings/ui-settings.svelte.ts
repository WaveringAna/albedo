import {
  ApiError,
  clearCatalog,
  patchSettingsGroup,
  readSettingsGroup,
} from '../api';
import { apiHome, type ApiHome } from '../api/transport';
import type { components } from '../api.gen';

type UI = components['schemas']['UISettings'];
type UIPatch = components['schemas']['UISettingsPatch'];
export type LiveOutput = components['schemas']['LiveOutput'];

/** What the daemon uses when the ui settings never chose. */
export const DEFAULT_LIVE_OUTPUT: LiveOutput = 'capped';

/** The three paces, each with the line that explains it. */
export const LIVE_OUTPUTS: {
  value: LiveOutput;
  label: string;
  help: string;
}[] = [
  { value: 'stream', label: 'stream', help: 'every frame' },
  {
    value: 'capped',
    label: 'capped',
    help: 'slow preview past 200 tok/s',
  },
  {
    value: 'off',
    label: 'off',
    help: 'replies appear when they finish, tool progress stays live',
  },
];

export type SessionLiveOutputChoice = {
  value: LiveOutput | null;
  label: string;
  help: string;
};

/** A session's choices: null follows the settings and names the value it follows. */
export function sessionLiveOutputChoices(
  global: LiveOutput,
): SessionLiveOutputChoice[] {
  return [
    {
      value: null,
      label: `default (${global})`,
      help: 'follow the settings',
    },
    ...LIVE_OUTPUTS,
  ];
}

/**
 * What /live-output answered, as one line: a read returns the configuration
 * and a change returns it as its resource. A choice of null may be left out.
 */
export function liveOutputAnswer(result: unknown, global: LiveOutput): string {
  type Configuration = { live_output?: LiveOutput | null };
  const record = result as
    (Configuration & { resource?: { value?: Configuration } }) | null;
  const configuration = record?.resource?.value ?? record;
  return describeLiveOutput(configuration?.live_output, global);
}

/** The one line a session's choice reads as, such as `off for this session`. */
export function describeLiveOutput(
  choice: LiveOutput | null | undefined,
  global: LiveOutput,
): string {
  const value = choice ?? global;
  const help = LIVE_OUTPUTS.find((item) => item.value === value)?.help ?? '';
  const source = choice ? 'for this session' : 'from the settings';
  return `live output: ${value} ${source} (${help})`;
}

/** The daemon's ui settings every client shares, under one validator. */
class UISettings {
  constructor(readonly machine = '') {}
  peerRevision = $state(0);
  name = $state('');
  liveOutput = $state<LiveOutput>(DEFAULT_LIVE_OUTPUT);
  prometheus = $state<{
    requested: boolean;
    status: NonNullable<UI['prometheus_status']>;
    restartRequired: boolean;
  } | null>(null);
  etag = $state('');
  error = $state<{ message: string; failedName?: string } | null>(null);
  saving = $state(false);
  #revision = 0;
  #patching = false;

  #take(value: UI, etag: string) {
    this.name = value.assistant_name ?? '';
    this.liveOutput = value.live_output ?? DEFAULT_LIVE_OUTPUT;
    // A save changes the request, never this daemon's startup result. Older
    // daemons omit both fields and cannot accept a metrics edit.
    const { prometheus: requested, prometheus_status: status } = value;
    this.prometheus =
      typeof requested === 'boolean' && status
        ? {
            requested,
            status,
            restartRequired: requested !== (status === 'running'),
          }
        : null;
    this.etag = etag;
  }

  async refresh() {
    const revision = ++this.#revision;
    // An invalidation can already be for a later write. Let the PATCH
    // settle, then read once for all invalidations during that request.
    if (this.#patching) return;
    try {
      const read = await readSettingsGroup<UI>('ui', undefined, this.machine);
      if (revision !== this.#revision) return;
      this.#take(read.value, read.etag);
      this.error = null;
    } catch (error) {
      if (revision === this.#revision) this.error = { message: String(error) };
    }
  }

  /** Saves against `etag`; on failure reads the group again and returns false. */
  async save(patch: UIPatch, etag = this.etag) {
    const revision = ++this.#revision;
    this.#patching = true;
    this.saving = true;
    this.error = null;
    try {
      const saved = await patchSettingsGroup<UI>(
        'ui',
        etag,
        patch,
        this.machine,
      );
      this.#patching = false;
      this.#take(saved.value, saved.etag);
      if (revision !== this.#revision) await this.refresh();
      return true;
    } catch (error) {
      this.#patching = false;
      await this.refresh();
      const message =
        patch.prometheus !== undefined &&
        error instanceof ApiError &&
        error.status === 412 &&
        this.prometheus
          ? 'Settings changed elsewhere. Your metrics change wasn’t saved. Refresh only reloads settings. Review the switch and toggle it again if needed.'
          : String(error);
      this.error = { message, failedName: patch.assistant_name };
      return false;
    } finally {
      this.saving = false;
    }
  }

  // Errors are shared across windows, but only the rejected draft can retry.
  recovery(draftName: string | null, saveName: () => Promise<void>) {
    return draftName !== null && this.error?.failedName === draftName.trim()
      ? { label: 'retry name', run: saveName }
      : { label: 'refresh', run: () => this.refresh() };
  }

  saveName(name: string, etag: string) {
    return this.save({ assistant_name: name.trim() }, etag);
  }
}

export const uiSettings = new UISettings();
const peerSettings = new WeakMap<ApiHome, UISettings>();

/** Peer chats share their daemon's assistant name and live output default. */
export function uiSettingsFor(machine: string) {
  if (!machine) return uiSettings;
  const home = apiHome(machine);
  let settings = peerSettings.get(home);
  if (!settings) {
    settings = new UISettings(machine);
    peerSettings.set(home, settings);
    void settings.refresh();
  }
  return settings;
}

export function refreshPeerSettings(machine: string) {
  clearCatalog(machine);
  const settings = peerSettings.get(apiHome(machine));
  if (!settings) return;
  settings.peerRevision++;
  return settings.refresh();
}
