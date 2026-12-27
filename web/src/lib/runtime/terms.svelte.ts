import {
  ApiError,
  patchSettingsGroup,
  readAuth,
  readSettingsGroup,
  type LoginTerms,
  type ProviderSettings,
} from '../api';
import type { components } from '../api.gen';
import { apiHome, type ApiHome } from '../api/transport';

type UISettings = components['schemas']['UISettings'];

/**
 * What a first message on a profile owes: the terms warning its sign-in
 * carries, until someone dismisses it on any client. A read that fails shows
 * no warning rather than holding the message.
 */
class Terms {
  constructor(readonly machine = '') {}
  #byExtension = new Map<string, LoginTerms>();
  #profiles: ProviderSettings | null = null;
  #dismissed = new Set<string>();
  #loading: Promise<void> | null = null;
  #readAt = -Infinity;

  /**
   * Reads the sign-ins, profiles and dismissals again, one read at a time and
   * at most once a minute: every chat that opens asks.
   */
  refresh(): Promise<void> {
    if (performance.now() - this.#readAt < 60_000) return Promise.resolve();
    this.#loading ??= this.#read().finally(() => (this.#loading = null));
    return this.#loading;
  }

  async #read() {
    try {
      const [auth, profiles, ui] = await Promise.all([
        readAuth(undefined, this.machine),
        readSettingsGroup<ProviderSettings>(
          'providers',
          undefined,
          this.machine,
        ),
        readSettingsGroup<UISettings>('ui', undefined, this.machine),
      ]);
      this.#byExtension = new Map(
        auth.providers.flatMap((login) =>
          login.terms ? [[login.id, login.terms] as const] : [],
        ),
      );
      this.#profiles = profiles.value;
      this.#dismissed = new Set(ui.value.dismissed_notices);
      this.#readAt = performance.now();
    } catch {
      // Keep what the last read found.
    }
  }

  /** The warning a message on profile (null: the default) still owes. */
  owed(profile: string | null | undefined): LoginTerms | null {
    const name = profile ?? this.#profiles?.default_profile;
    const settings = name ? this.#profiles?.profiles[name] : undefined;
    if (!settings || settings.has_key) return null;
    const terms = this.#byExtension.get(settings.extension);
    return terms && !this.#dismissed.has(terms.id) ? terms : null;
  }

  /**
   * Records id as dismissed for every client. A list another client changed
   * first is read again, so neither dismissal is lost; a save that fails
   * leaves other pages to ask once more.
   */
  async dismiss(id: string) {
    this.#dismissed.add(id);
    for (let attempt = 0; attempt < 2; attempt++) {
      try {
        const ui = await readSettingsGroup<UISettings>(
          'ui',
          undefined,
          this.machine,
        );
        if (ui.value.dismissed_notices.includes(id)) return;
        await patchSettingsGroup<UISettings>(
          'ui',
          ui.etag,
          {
            dismissed_notices: [...ui.value.dismissed_notices, id],
          },
          this.machine,
        );
        return;
      } catch (error) {
        if (!(error instanceof ApiError && error.status === 412)) return;
      }
    }
  }
}

const warnings = new WeakMap<ApiHome, Terms>();

export function termsFor(machine: string) {
  const home = apiHome(machine);
  let terms = warnings.get(home);
  if (!terms) {
    terms = new Terms(machine);
    warnings.set(home, terms);
  }
  return terms;
}
