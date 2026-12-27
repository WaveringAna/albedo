<script lang="ts">
  import type { Attachment } from 'svelte/attachments';
  import SettingsPanel from './SettingsPanel.svelte';
  import SettingsPane from './SettingsPane.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Combobox from '../ui/parts/Combobox.svelte';
  import Field from '../ui/parts/Field.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Input from '../ui/parts/Input.svelte';
  import Segmented from '../ui/parts/Segmented.svelte';
  import Switch from '../ui/parts/Switch.svelte';
  import { copyText } from '../api';
  import { notifications } from '../sessions/notifications.svelte';
  import {
    ACCENTS,
    DEFAULTS,
    FONT_FALLBACK,
    fontStack,
    prefs,
    readPalette,
    SEASONS,
    KEPT_BOARDS_MAX,
    KEPT_BOARDS_MIN,
    MODEL_NAMES,
    type ModelNames,
    type Mode,
    type Palette,
    type Theme,
  } from '../ui/prefs.svelte';
  import { SIZE_MAX, SIZE_MIN, TEXT_DEFAULTS } from '../ui/foundation/type';

  import {
    fontLibrary,
    type CatalogFamily,
    type Family,
    type FontCategory,
  } from '../ui/foundation/font-library.svelte';
  import {
    LIVE_OUTPUTS,
    uiSettings,
    type LiveOutput,
  } from './ui-settings.svelte';
  let draftName = $state<string | null>(null);
  let editETag = '';
  async function saveName() {
    if (draftName === null || uiSettings.saving) return;
    if (await uiSettings.saveName(draftName, editETag)) draftName = null;
    else editETag = uiSettings.etag;
  }
  async function saveLiveOutput(value: LiveOutput) {
    if (value === uiSettings.liveOutput || uiSettings.saving) return;
    await uiSettings.save({ live_output: value });
  }
  const uid = $props.id();
  let { section }: { section: 'appearance' | 'layout' | 'notifications' } =
    $props();
  let editing = $state<Mode>(prefs.resolved);
  let notice = $state('');

  const palette = $derived(prefs.palettes[editing]);
  // Choosing a theme edits the colours of the mode it shows.
  $effect(() => {
    editing = prefs.resolved;
  });
  const themes: { id: Theme; label: string }[] = [
    { id: 'system', label: 'system' },
    { id: 'light', label: 'light' },
    { id: 'dark', label: 'dark' },
  ];
  const namesExample: Record<ModelNames, string> = {
    ids: 'claude-opus-5-5',
    lowercase: 'claude opus 5.5',
    names: 'Claude Opus 5.5',
  };
  const keptBoardCounts = Array.from(
    { length: KEPT_BOARDS_MAX - KEPT_BOARDS_MIN + 1 },
    (_, i) => ({
      value: String(KEPT_BOARDS_MIN + i),
      label: String(KEPT_BOARDS_MIN + i),
    }),
  );
  const modelNameOptions = MODEL_NAMES.map((names) => ({
    value: names,
    label: namesExample[names],
  }));
  /** The switches that each flip one browser preference. */
  type Flag =
    | 'animateFaces'
    | 'blinkCursor'
    | 'dots'
    | 'tiledBoards'
    | 'focusOnHover'
    | 'canvasOnPhone'
    | 'sidebarRight'
    | 'deskLeft'
    | 'collapseTraces'
    | 'showHonchoRecall'
    | 'compactBars'
    | 'compactComposer'
    | 'closeNotes';
  type Colour =
    'accent' | 'background' | 'foreground' | 'added' | 'danger' | 'you';
  const fields: {
    key: Exclude<Colour, 'you'>;
    label: string;
  }[] = [
    { key: 'accent', label: 'accent' },
    { key: 'background', label: 'background' },
    { key: 'foreground', label: 'foreground' },
    { key: 'danger', label: 'errors / removals' },
    { key: 'added', label: 'additions' },
  ];

  function set(change: Partial<Palette>) {
    prefs.palettes[editing] = { ...palette, ...change };
  }

  /** A typed hex applies once it is whole; anything else waits, and blur shows the current value again. */
  function typed(key: Colour, value: string) {
    if (key === 'you' && !value.trim()) {
      set({ you: null });
      return;
    }
    const hex = value.trim().startsWith('#')
      ? value.trim()
      : `#${value.trim()}`;
    if (/^#[0-9a-f]{6}$/i.test(hex)) set({ [key]: hex.toLowerCase() });
  }

  type FontKey = 'ui' | 'code';
  /** A row in a font list: a family to pick, one from the catalogue to add, or the row that asks the browser for installed families. */
  type FontRow =
    | { kind: 'font'; value: string; label: string; added?: boolean }
    | { kind: 'catalog'; family: CatalogFamily }
    | { kind: 'list' }
    | { kind: 'more' };

  const fontFields: {
    key: FontKey;
    label: string;
    sample: string;
    /** The catalogue category this field searches, if only one fits. */
    category?: FontCategory;
    /** Families that suit albedo but can't ship with it; `value` is what the field takes. */
    suggested: { label: string; value: string }[];
  }[] = [
    {
      key: 'ui',
      label: 'interface',
      sample: 'Rag Quiz 0123 · ffi &',
      suggested: [
        { label: 'Inter', value: 'Inter' },
        { label: 'Hanken Grotesk', value: 'Hanken Grotesk' },
        { label: 'IBM Plex Sans', value: 'IBM Plex Sans' },
        {
          label: 'Atkinson Hyperlegible Next',
          value: 'Atkinson Hyperlegible Next',
        },
        { label: 'Geist', value: 'Geist' },
        { label: 'system', value: 'system-ui' },
      ],
    },
    {
      key: 'code',
      label: 'code',
      sample: '0O 1lI {}[] => != // ~/albedo',
      category: 'monospace',
      suggested: [
        { label: 'JetBrains Mono', value: 'JetBrains Mono' },
        { label: 'IBM Plex Mono', value: 'IBM Plex Mono' },
        { label: 'Commit Mono', value: 'Commit Mono' },
        { label: 'Iosevka', value: 'Iosevka' },
        { label: 'Geist Mono', value: 'Geist Mono' },
        { label: 'Paper Mono', value: 'Paper Mono' },
        { label: 'JuliaMono', value: 'JuliaMono' },
        { label: 'Berkeley Mono', value: 'Berkeley Mono' },
        { label: 'SF Mono / Menlo', value: 'SF Mono, Menlo' },
      ],
    },
  ];
  const canListFonts = 'queryLocalFonts' in window;
  /** Families installed here, once the person has asked the browser for them. */
  let installed = $state<string[] | null>(null);
  let listing = $state(false);
  let fontQuery = $state<Record<FontKey, string>>({ ui: '', code: '' });
  /** Whether the person opened 'more fonts' for a field; nothing asks Bunny Fonts before that or a typed search. */
  let browsing = $state<Record<FontKey, boolean>>({ ui: false, code: false });
  /** The catalogue's answer for each field's query, or null while it is asked. */
  let catalog = $state<Record<FontKey, CatalogFamily[] | null>>({
    ui: [],
    code: [],
  });
  /** Why the last catalogue search failed, per field. */
  let catalogError = $state<Record<FontKey, string>>({ ui: '', code: '' });

  // Ask the catalogue for what is typed, a moment after typing stops.
  for (const field of fontFields)
    $effect(() => {
      const query = fontQuery[field.key].trim();
      if (!query && !browsing[field.key]) {
        catalog[field.key] = [];
        return;
      }
      const request = new AbortController();
      catalog[field.key] = null;
      catalogError[field.key] = '';
      const timer = setTimeout(async () => {
        try {
          const found = await fontLibrary.search(query, {
            category: field.category,
            signal: request.signal,
          });
          if (!request.signal.aborted) catalog[field.key] = found.slice(0, 30);
        } catch (error) {
          if (request.signal.aborted) return;
          catalog[field.key] = [];
          catalogError[field.key] =
            error instanceof Error ? error.message : String(error);
        }
      }, 200);
      return () => {
        clearTimeout(timer);
        request.abort();
      };
    });

  async function findFonts() {
    listing = true;
    try {
      const fonts: { family: string }[] = await (
        window as unknown as {
          queryLocalFonts: () => Promise<{ family: string }[]>;
        }
      ).queryLocalFonts();
      installed = [...new Set(fonts.map((font) => font.family))].sort((a, b) =>
        a.localeCompare(b),
      );
    } catch {
      installed = null;
      say("couldn't list fonts installed on this device");
    } finally {
      listing = false;
    }
  }

  // A family is here when text set in it measures differently from text set
  // in each generic face; document.fonts.check says yes to unknown names.
  const probe = document.createElement('canvas').getContext('2d');
  const presence = new Map<string, boolean>();
  function installedHere(value: string): boolean {
    return value.split(',').some((part) => {
      const name = part.trim().replace(/^["']|["']$/g, '');
      if (!name || /^(system-ui|ui-|serif|sans-serif|monospace)/i.test(name))
        return true;
      if (presence.has(name)) return presence.get(name)!;
      let found = true;
      if (probe) {
        const width = (font: string) => {
          probe.font = font;
          return probe.measureText('mmmmmmmmmmlli 0O1I {}').width;
        };
        found = ['monospace', 'serif', 'sans-serif'].some(
          (generic) =>
            width(`72px "${name}", ${generic}`) !== width(`72px ${generic}`),
        );
      }
      presence.set(name, found);
      return found;
    });
  }

  function fontGroups(field: (typeof fontFields)[number]) {
    const { key, category } = field;
    const query = fontQuery[key].trim().toLowerCase();
    const browse = browsing[key];
    const matches = (label: string) =>
      !query || label.toLowerCase().includes(query);
    const fits = (family: Family) =>
      category ? family.category === category : family.category !== 'monospace';
    const font = (label: string, value: string, added = false): FontRow => ({
      kind: 'font',
      label,
      value,
      added,
    });
    const current = prefs.fonts[key];
    const fallbackName = fontLibrary.defaults[key];
    const ours = new Set(
      [...fontLibrary.shipped, ...fontLibrary.added].map((family) =>
        family.family.toLowerCase(),
      ),
    );
    const found = catalog[key];
    return [
      {
        id: 'current',
        label: 'in use',
        items: query
          ? []
          : [
              font(
                current ||
                  (fallbackName ? `default · ${fallbackName}` : 'default'),
                current,
              ),
            ],
      },
      {
        id: 'shipped',
        label: 'shipped with albedo',
        items: fontLibrary.shipped
          .filter((family) => fits(family) && matches(family.family))
          .map((family) => font(family.family, family.family)),
      },
      {
        id: 'added',
        label: 'added to albedo',
        items: fontLibrary.added
          .filter((family) => fits(family) && matches(family.family))
          .map((family) => font(family.family, family.family, true)),
      },
      {
        id: 'suggested',
        label: 'suggested',
        items: field.suggested
          .filter(
            (family) =>
              matches(family.label) && !ours.has(family.value.toLowerCase()),
          )
          .map((family) => font(family.label, family.value)),
      },
      ...(canListFonts
        ? [
            {
              id: 'local',
              label: 'on this computer',
              items: installed
                ? installed
                    .filter(matches)
                    .slice(0, 200)
                    .map((family) => font(family, family))
                : listing
                  ? []
                  : [{ kind: 'list' } as FontRow],
              loading: listing ? 'asking the browser…' : undefined,
              note:
                installed && !installed.length
                  ? 'the browser listed no fonts'
                  : undefined,
            },
          ]
        : []),
      {
        id: 'catalog',
        label: 'more fonts',
        items:
          !query && !browse
            ? [{ kind: 'more' } as FontRow]
            : (found ?? [])
                .filter((family) => !ours.has(family.family.toLowerCase()))
                .map((family): FontRow => ({ kind: 'catalog', family })),
        loading: found ? undefined : 'searching Bunny Fonts…',
        note: !found
          ? undefined
          : catalogError[key] ||
            (query && !found.length
              ? 'nothing on Bunny Fonts by that name'
              : undefined),
      },
    ];
  }

  /** Families albedo serves itself; their faces are declared, so they draw without a probe. */
  function served(value: string): boolean {
    const name = value.toLowerCase();
    return [...fontLibrary.shipped, ...fontLibrary.added].some(
      (family) => family.family.toLowerCase() === name,
    );
  }

  // Bumps whenever the browser finishes loading faces, so rows redraw.
  let faces = $state(0);
  $effect(() => {
    const loaded = () => faces++;
    document.fonts.addEventListener('loadingdone', loaded);
    return () => document.fonts.removeEventListener('loadingdone', loaded);
  });
  const asked = new Set<string>();

  /** The family a row draws in, if it has one. */
  function rowFamily(row: FontRow): string {
    return row.kind === 'font'
      ? row.value
      : row.kind === 'catalog'
        ? row.family.family
        : '';
  }

  /** Whether a row can be drawn in its own face yet, and if not, why. */
  function fontState(row: FontRow): { ready: boolean; note: string } {
    void faces;
    if (row.kind === 'catalog') {
      const state = fontLibrary.previewing[row.family.family];
      if (state === 'ready') return { ready: true, note: '' };
      if (state === 'error')
        return { ready: false, note: "couldn't load a preview" };
      return { ready: false, note: 'loading…' };
    }
    if (row.kind !== 'font' || !row.value) return { ready: true, note: '' };
    if (served(row.value)) {
      const face = `16px "${row.value}"`;
      if (document.fonts.check(face)) return { ready: true, note: '' };
      if (!asked.has(face)) {
        asked.add(face);
        void document.fonts.load(face).then(() => faces++);
      }
      return { ready: false, note: 'loading…' };
    }
    return installedHere(row.value)
      ? { ready: true, note: '' }
      : { ready: false, note: 'not on this computer' };
  }

  function rowFace(key: FontKey, row: FontRow): string {
    const fallback = FONT_FALLBACK[key];
    const value = rowFamily(row);
    if (!value || !fontState(row).ready) return fallback;
    return fontStack(value, fallback) ?? fallback;
  }

  /** Where a row's family comes from, for the preview's heading. */
  function rowSource(row: FontRow): string {
    if (row.kind === 'catalog') return 'Bunny Fonts';
    if (row.kind !== 'font') return '';
    if (!row.value) return "albedo's default";
    const name = row.value.toLowerCase();
    const listed = (families: Family[]) =>
      families.some((family) => family.family.toLowerCase() === name);
    if (listed(fontLibrary.added)) return 'Bunny Fonts · added';
    if (listed(fontLibrary.shipped)) return 'shipped with albedo';
    return installedHere(row.value)
      ? 'on this computer'
      : 'not on this computer';
  }

  /** Previews a catalogue family once its row scrolls into view, so the rows you see differ at a glance. */
  function previewWhenSeen(family: CatalogFamily): Attachment<HTMLElement> {
    return (row) => {
      const seen = new IntersectionObserver((entries) => {
        if (!entries.some((entry) => entry.isIntersecting)) return;
        seen.disconnect();
        if (!fontLibrary.previewing[family.family])
          fontLibrary.preview($state.snapshot(family));
      });
      seen.observe(row);
      return () => seen.disconnect();
    };
  }

  function rowKey(row: FontRow): string {
    if (row.kind === 'font') return `font:${row.label}:${row.value}`;
    if (row.kind === 'catalog') return `catalog:${row.family.id}`;
    return row.kind;
  }

  /** Picks a family, adds one from the catalogue first, or lists installed families. */
  function pickFont(key: FontKey, row: FontRow): boolean | void {
    if (row.kind === 'list') {
      void findFonts();
      return false;
    }
    if (row.kind === 'more') {
      browsing[key] = true;
      return false;
    }
    if (row.kind === 'catalog') {
      const name = row.family.family;
      void fontLibrary.add($state.snapshot(row.family)).then(
        () => (prefs.fonts = { ...prefs.fonts, [key]: name }),
        (error) =>
          say(
            `couldn't add ${name}: ${error instanceof Error ? error.message : error}`,
          ),
      );
      return false;
    }
    prefs.fonts = { ...prefs.fonts, [key]: row.value };
  }

  /** A catalogue row's add state, at its end: a percentage, a failure, or nothing yet. */
  function addNote(row: CatalogFamily): string {
    const progress = fontLibrary.adding[row.family];
    if (progress === 'error') return "couldn't add";
    if (progress !== undefined) return `${Math.round(progress * 100)}%`;
    return '';
  }

  function say(text: string) {
    notice = text;
    setTimeout(() => notice === text && (notice = ''), 2200);
  }

  async function copyTheme() {
    await copyText(
      JSON.stringify(
        { light: prefs.palettes.light, dark: prefs.palettes.dark },
        null,
        2,
      ),
    );
    say('copied both modes (˶ᵔ ᵕ ᵔ˶)');
  }

  async function pasteTheme() {
    try {
      const given = JSON.parse(await navigator.clipboard.readText());
      // A whole theme has both modes; a lone palette is for the mode being edited.
      if (given?.light || given?.dark) {
        if (given.light)
          prefs.palettes.light = readPalette(given.light, 'light');
        if (given.dark) prefs.palettes.dark = readPalette(given.dark, 'dark');
      } else prefs.palettes[editing] = readPalette(given, editing);
      say('theme pasted ✧');
    } catch {
      say("couldn't paste the theme");
    }
  }

  /** Arrow keys move within a radio group, as native radios do. */
  function arrows<T>(
    event: KeyboardEvent,
    options: T[],
    current: T,
    choose: (value: T) => void,
  ) {
    const step = { ArrowRight: 1, ArrowDown: 1, ArrowLeft: -1, ArrowUp: -1 }[
      event.key
    ];
    if (!step) return;
    event.preventDefault();
    const group = event.currentTarget as HTMLElement;
    choose(
      options[
        (options.indexOf(current) + step + options.length) % options.length
      ],
    );
    queueMicrotask(() =>
      group.querySelector<HTMLElement>('[aria-checked="true"]')?.focus(),
    );
  }
</script>

{#snippet toggle(flag: Flag, label: string, help: string)}
  <div class="row">
    <Field inline {label} {help}>
      {#snippet control({ id, describedby })}
        <Switch
          {id}
          aria-describedby={describedby}
          bind:checked={prefs[flag]}
        />
      {/snippet}
    </Field>
  </div>
{/snippet}

{#snippet slider(
  label: string,
  value: number,
  min: number,
  max: number,
  unit: string,
  onchange: (value: number) => void,
)}
  <div class="row slider-field">
    <Field {label}>
      {#snippet control({ id })}
        <div class="slider-row">
          <input
            {id}
            class="slider"
            type="range"
            {min}
            {max}
            {value}
            style:--v="{((value - min) / (max - min)) * 100}%"
            aria-label={unit === 'px' ? `${label} size, in pixels` : undefined}
            oninput={(event) => onchange(Number(event.currentTarget.value))}
          />
          <output for={id}>{value}{unit}</output>
        </div>
      {/snippet}
    </Field>
  </div>
{/snippet}

<SettingsPane>
  {#if section === 'notifications'}
    <SettingsPanel>
      <div class="row">
        <Field
          inline
          label="notify me when work finishes"
          help="while this tab is hidden, get system notifications for work that finishes in pinned sessions or sessions on open boards. agent mail alerts its recipient."
        >
          {#snippet control({ id, describedby })}
            <Switch
              {id}
              aria-describedby="{describedby} notification-status"
              checked={notifications.enabled &&
                notifications.permission === 'granted'}
              disabled={!notifications.supported || notifications.requesting}
              onchange={() => notifications.toggle()}
            />
          {/snippet}
        </Field>
      </div>
      <p class="note" id="notification-status" role="status">
        {#if !notifications.supported}system notifications are unavailable in
          this browser. tab counts still work.
        {:else if notifications.error}{notifications.error}
        {:else if notifications.requesting}waiting for the browser’s permission…
        {:else if notifications.permission === 'denied'}notifications are
          blocked. allow them in this site’s browser settings, then turn this
          on.
        {:else}tab counts are always on, and clear when you return.{/if}
      </p>
    </SettingsPanel>
  {/if}
  {#if section === 'appearance'}
    <SettingsPanel>
      <div class="group">
        <h3 id="theme-label">theme</h3>
        <div
          class="themes"
          role="radiogroup"
          aria-labelledby="theme-label"
          tabindex="-1"
          onkeydown={(event) =>
            arrows(
              event,
              themes.map((theme) => theme.id),
              prefs.theme,
              (id) => (prefs.theme = id),
            )}
        >
          {#each themes as theme (theme.id)}
            <button
              role="radio"
              aria-checked={prefs.theme === theme.id}
              tabindex={prefs.theme === theme.id ? 0 : -1}
              onclick={() => (prefs.theme = theme.id)}
            >
              <span class="preview" aria-hidden="true">
                {#each theme.id === 'system' ? (['light', 'dark'] as const) : [theme.id as Mode] as mode (mode)}
                  <span
                    class="half"
                    style:--bg={prefs.palettes[mode].background}
                    style:--ink={prefs.palettes[mode].foreground}
                    style:--tint={prefs.palettes[mode].accent}
                    data-mode={mode}
                  >
                    <span class="window">
                      <span class="line"></span><span class="line short"></span>
                    </span>
                  </span>
                {/each}
              </span>
              {theme.label}
            </button>
          {/each}
        </div>
        {#if prefs.theme === 'system'}<p class="note">
            currently {prefs.resolved}
          </p>{/if}
      </div>
    </SettingsPanel>

    <SettingsPanel>
      <div class="group">
        <div class="heading">
          <h3 id="colors-label">colours</h3>
          <Segmented
            size="sm"
            label="Mode to edit"
            options={[
              { value: 'light', label: 'light' },
              { value: 'dark', label: 'dark' },
            ]}
            bind:value={editing}
          />
        </div>

        <div class="seasons" aria-label="Seasons">
          {#each SEASONS as season (season.id)}
            {@const on =
              palette.background === season[editing].background &&
              palette.foreground === season[editing].foreground}
            <button
              aria-pressed={on}
              style:--bg={season[editing].background}
              style:--ink={season[editing].foreground}
              style:--tint={season[editing].accent}
              title="madoromi {season.id}, {season.label}"
              onclick={() => prefs.season(season.id)}
            >
              <span class="kanji">{season.kanji}</span>{season.id}
            </button>
          {/each}
        </div>

        <div class="presets" aria-label="Accent presets">
          {#each ACCENTS as accent (accent.id)}
            <button
              class="preset"
              aria-pressed={palette.accent === accent[editing]}
              style:--swatch={accent[editing]}
              title={accent.label}
              aria-label="accent {accent.label}"
              onclick={() => set({ accent: accent[editing] })}
            ></button>
          {/each}
        </div>
      </div>

      <SettingsPanel summary="custom colours">
        <div class="colors">
          {#each fields as field (field.key)}
            <label class="color">
              <span>{field.label}</span>
              <span class="pick" style:--swatch={palette[field.key]}>
                <input
                  type="color"
                  value={palette[field.key]}
                  oninput={(event) =>
                    set({ [field.key]: event.currentTarget.value })}
                  aria-label="{field.label} colour"
                />
              </span>
              <Input
                size="sm"
                mono
                value={palette[field.key]}
                spellcheck="false"
                maxlength={7}
                aria-label="{field.label} hex"
                oninput={(event) => typed(field.key, event.currentTarget.value)}
                onblur={(event) =>
                  (event.currentTarget.value = palette[field.key])}
              />
            </label>
          {/each}
          <label class="color">
            <span>you / speaker</span>
            <span class="pick" style:--swatch={palette.you ?? 'var(--you)'}>
              <input
                type="color"
                value={palette.you ?? '#808080'}
                oninput={(event) => set({ you: event.currentTarget.value })}
                aria-label="you / speaker colour"
              />
            </span>
            <Input
              size="sm"
              mono
              value={palette.you ?? ''}
              placeholder="auto"
              spellcheck="false"
              maxlength={7}
              aria-label="you / speaker hex"
              oninput={(event) => typed('you', event.currentTarget.value)}
              onblur={(event) =>
                (event.currentTarget.value = palette.you ?? '')}
            />
          </label>
          <p class="note">
            leave the speaker colour empty to follow the accent. additions also
            colour successful activity.
          </p>
        </div>

        {@render slider('contrast', palette.contrast, 0, 100, '', (contrast) =>
          set({ contrast }),
        )}

        <div class="actions">
          <Button
            onclick={() => prefs.reset(editing)}
            disabled={JSON.stringify(palette) ===
              JSON.stringify(DEFAULTS[editing])}
          >
            reset {editing}
          </Button>
          <Button onclick={copyTheme}>copy theme</Button>
          <Button onclick={pasteTheme}>paste theme</Button>
        </div>
      </SettingsPanel>
      {#if notice}<p class="note" role="status">{notice}</p>{/if}
    </SettingsPanel>

    <SettingsPanel>
      <h3>text</h3>
      {@render slider(
        'chrome text',
        prefs.text.ui,
        SIZE_MIN,
        SIZE_MAX,
        'px',
        (ui) => (prefs.text = { ...prefs.text, ui }),
      )}
      <div class="row">
        <Field
          inline
          label="canvas text at its own size"
          help="set a separate size for text inside canvas windows."
        >
          {#snippet control({ id, describedby })}
            <Switch
              {id}
              aria-describedby={describedby}
              bind:checked={prefs.text.own}
            />
          {/snippet}
        </Field>
      </div>
      {#if prefs.text.own}
        {@render slider(
          'canvas text',
          prefs.text.canvas,
          SIZE_MIN,
          SIZE_MAX,
          'px',
          (canvas) => (prefs.text = { ...prefs.text, canvas }),
        )}
      {/if}
      <div class="actions">
        <Button
          onclick={() => (prefs.text = { ...TEXT_DEFAULTS })}
          disabled={JSON.stringify(prefs.text) ===
            JSON.stringify(TEXT_DEFAULTS)}
        >
          default sizes
        </Button>
      </div>
      <SettingsPanel summary="font families">
        {#each fontFields as field (field.key)}
          <div class="font">
            <Field label={field.label}>
              {#snippet control({ id })}
                <Combobox
                  {id}
                  label="{field.label} font"
                  placeholder="default"
                  free
                  none="no family by that name here; it still applies as typed"
                  bind:value={
                    () => prefs.fonts[field.key],
                    (value) =>
                      (prefs.fonts = { ...prefs.fonts, [field.key]: value })
                  }
                  bind:query={fontQuery[field.key]}
                  groups={fontGroups(field)}
                  key={rowKey}
                  selected={(row) =>
                    row.kind === 'font' && row.value === prefs.fonts[field.key]}
                  onpick={(row) => pickFont(field.key, row)}
                  removable={(row) => row.kind === 'font' && !!row.added}
                  onremove={(row) =>
                    row.kind === 'font' && void fontLibrary.remove(row.value)}
                  onactive={(row) =>
                    row?.kind === 'catalog' &&
                    fontLibrary.preview($state.snapshot(row.family))}
                  onopen={() => void fontLibrary.load()}
                >
                  {#snippet row(row)}
                    {#if row.kind === 'more'}
                      <Icon name="globe" />
                      <span class="body">
                        <span class="title">browse Bunny Fonts</span>
                        <span class="desc">
                          {field.category
                            ? 'monospace families to add to albedo'
                            : 'families to add to albedo'}
                        </span>
                      </span>
                    {:else if row.kind === 'list'}
                      <Icon name="search" />
                      <span class="body">
                        <span class="title">list fonts on this computer</span>
                        <span class="desc">the browser asks first</span>
                      </span>
                    {:else if row.kind === 'catalog'}
                      {@const state = fontState(row)}
                      {@const adding = addNote(row.family)}
                      <span
                        class="body face"
                        style:font-family={rowFace(field.key, row)}
                        {@attach previewWhenSeen(row.family)}
                      >
                        <span class="title">{row.family.family}</span>
                        <span class="desc" class:quiet={!state.ready}>
                          {state.ready ? field.sample : state.note}
                        </span>
                      </span>
                      {#if adding}<span class="meta">{adding}</span>{:else}<Icon
                          name="plus"
                          size={14}
                        />{/if}
                    {:else}
                      {@const state = fontState(row)}
                      <span
                        class="body face"
                        style:font-family={rowFace(field.key, row)}
                      >
                        <span class="title">{row.label}</span>
                        <span class="desc" class:quiet={!state.ready}>
                          {state.ready ? field.sample : state.note}
                        </span>
                      </span>
                    {/if}
                  {/snippet}
                  {#snippet preview(row, beside)}
                    {@const shown =
                      row && (row.kind === 'font' || row.kind === 'catalog')
                        ? row
                        : {
                            kind: 'font' as const,
                            label:
                              prefs.fonts[field.key] ||
                              `default · ${fontLibrary.defaults[field.key]}`,
                            value: prefs.fonts[field.key],
                          }}
                    {@const face = rowFace(field.key, shown)}
                    {@const state = fontState(shown)}
                    {#if shown.kind === 'font' || shown.kind === 'catalog'}
                      <div class="specimen">
                        <header>
                          <span class="name" style:font-family={face}>
                            {shown.kind === 'font'
                              ? shown.label
                              : shown.family.family}
                          </span>
                          <span class="source">
                            {rowSource(shown)}{state.ready
                              ? ''
                              : ` · ${state.note}`}
                          </span>
                        </header>
                        {#if !beside}
                          <p class="glance" style:font-family={face}>
                            {field.key === 'ui'
                              ? 'The build passed on its second try.'
                              : '0O 1lI => != >= "ok" // ~'}
                          </p>
                        {:else if field.key === 'ui'}
                          <div class="prose" style:font-family={face}>
                            <h4>what changed overnight</h4>
                            <p>
                              The <strong>build</strong> passed on its second
                              try, and the
                              <em>flaky</em> upload test now waits for its port.
                              Run
                              <code>nix flake check</code> before you merge.
                            </p>
                            <ul>
                              <li>
                                three files changed in <code>web/src/lib</code>
                              </li>
                            </ul>
                          </div>
                        {:else}
                          <pre class="code" style:font-family={face}><code
                              ><span class="c">// 0O 1lI: which is which?</span>
<span class="k">const</span> <span class="f">ok</span> = (r) <span class="k"
                                >=></span
                              > r.id != <span class="n">0</span>;
<span class="k">if</span> (n >= <span class="n">10</span> && s !== <span
                                class="s">"albedo"</span
                              >) {'{'}
  <span class="k">return</span> {'{'} list: [<span class="n">1</span>, <span
                                class="n">2</span
                              >] {'}'};
{'}'}
<span class="k">let</span> p = <span class="s">'~/albedo'</span> <span class="c"
                                >{'// -> <= |>'}</span
                              ></code
                            ></pre>
                        {/if}
                      </div>
                    {/if}
                  {/snippet}
                </Combobox>
              {/snippet}
            </Field>
            <p
              class="sample"
              style:font-family={fontStack(
                prefs.fonts[field.key],
                FONT_FALLBACK[field.key],
              ) ?? FONT_FALLBACK[field.key]}
            >
              {field.sample}
            </p>
          </div>
        {/each}
        <div class="actions">
          <Button
            onclick={() => (prefs.fonts = { ...prefs.fonts, ui: '', code: '' })}
            disabled={!prefs.fonts.ui && !prefs.fonts.code}
          >
            default fonts
          </Button>
        </div>
        <p class="note">
          any font installed on this computer, by name; a comma adds fallbacks.
          the same fonts apply on every albedo web port in this browser. nothing
          asks fonts.bunny.net until you search for a font or browse it.
        </p>
      </SettingsPanel>
    </SettingsPanel>

    <SettingsPanel summary="motion">
      {@render toggle(
        'animateFaces',
        'animate session faces',
        'let a session’s face move while it works.',
      )}
      {@render toggle(
        'blinkCursor',
        'blink terminal cursor',
        'applies to newly opened terminals.',
      )}
    </SettingsPanel>
    <SettingsPanel>
      <div class="row-text">
        <Field
          label="assistant name"
          help="shared by all clients on this daemon"
        >
          {#snippet control({ id, describedby })}
            <Input
              {id}
              aria-describedby={describedby}
              value={draftName ?? uiSettings.name}
              disabled={!uiSettings.etag || uiSettings.saving}
              oninput={(event) => {
                if (draftName === null) editETag = uiSettings.etag;
                draftName = event.currentTarget.value;
              }}
              onchange={saveName}
              onkeydown={(event) => {
                if (event.key === 'Enter') event.currentTarget.blur();
              }}
              placeholder="albedo"
              maxlength={80}
            />
          {/snippet}
        </Field>
      </div>
      <div class="row">
        <Field
          label="live output"
          help="how replies stream in sessions that don't choose their own. shared by all clients on this daemon."
        >
          {#snippet control({ describedby })}
            <div class="fit">
              <Segmented
                label="live output"
                describedby="{describedby} {uid}-paces"
                options={LIVE_OUTPUTS}
                disabled={!uiSettings.etag || uiSettings.saving}
                bind:value={
                  () => uiSettings.liveOutput, (value) => saveLiveOutput(value)
                }
              />
            </div>
          {/snippet}
        </Field>
        <dl class="paces" id="{uid}-paces">
          {#each LIVE_OUTPUTS as pace (pace.value)}
            <div>
              <dt>{pace.label}</dt>
              <dd>{pace.help}</dd>
            </div>
          {/each}
        </dl>
      </div>
      {#if uiSettings.prometheus}
        {@const metrics = uiSettings.prometheus}
        <div class="row">
          <Field
            inline
            label="Prometheus metrics"
            help="opt in to a local metrics endpoint for the shared daemon. changes apply on restart."
          >
            {#snippet control({ id, describedby })}
              <Switch
                {id}
                aria-describedby="{describedby} {uid}-metrics"
                checked={metrics.requested}
                disabled={!uiSettings.etag || uiSettings.saving}
                onclick={(event) => {
                  event.preventDefault();
                  void uiSettings.save({ prometheus: !metrics.requested });
                }}
              />
            {/snippet}
          </Field>
          <p class="note metrics" id="{uid}-metrics" role="status">
            last daemon start:
            {#if metrics.status === 'running'}running.
            {:else if metrics.status === 'off'}off.
            {:else if metrics.status === 'unconfigured'}missing configuration.
            {:else if metrics.status === 'invalid_config'}invalid configuration.
              check the daemon startup logs.
            {:else if metrics.status === 'bind_failed'}the daemon could not bind
              the metrics port.
            {/if}
            {#if metrics.restartRequired}
              {#if !metrics.requested}
                restart the daemon to stop metrics.
              {:else if metrics.status === 'bind_failed'}
                check that the port is available, then restart the daemon.
              {:else}
                the operator must restart the daemon with ALBEDO_METRICS_PORT
                and ALBEDO_METRICS_TOKEN set.
              {/if}
            {/if}
          </p>
        </div>
      {/if}
      {#if uiSettings.error}
        {@const action = uiSettings.recovery(draftName, saveName)}
        <p class="error" role="alert">
          {uiSettings.error.message}
          <Button size="sm" onclick={action.run}>{action.label}</Button>
        </p>
      {/if}
    </SettingsPanel>
  {/if}
  {#if section === 'layout'}
    <SettingsPanel summary="canvas and boards" open>
      {@render toggle(
        'dots',
        'dots on the canvas',
        'show a dotted grid behind canvas windows.',
      )}
      <div class="row">
        <Field
          label="boards kept ready"
          help="boards kept ready open faster and use memory while you're on another board."
        >
          {#snippet control()}
            <div class="fit">
              <Segmented
                label="boards kept ready"
                options={keptBoardCounts}
                bind:value={
                  () => String(prefs.keptBoards),
                  (count) => (prefs.keptBoards = Number(count))
                }
              />
            </div>
          {/snippet}
        </Field>
      </div>
      {@render toggle(
        'tiledBoards',
        'new boards as tiles',
        'open new boards tiled. change an existing board from the command palette.',
      )}
      {@render toggle(
        'focusOnHover',
        'focus on hover',
        'select a tiled window under the pointer. typing focus stays where it is.',
      )}
      {@render toggle(
        'canvasOnPhone',
        'canvas on small screens',
        'on a phone, albedo shows one chat at a time and opens changes inside it. turn this on for the canvas instead.',
      )}
    </SettingsPanel>
    <SettingsPanel summary="sidebar">
      {@render toggle(
        'sidebarRight',
        'sessions on the right',
        'the sidebar sits on the right, and search and settings move to the left of the top bar.',
      )}
      <div class="row-text">
        <Field
          label="default session filter"
          help="the tokens a session list starts from while its search is empty. typing a search uses only the tokens you type, and is:children drops the default too, so it never hides what you look for. try -is:children -is:empty or -is:archived, or leave it empty."
        >
          {#snippet control({ id, describedby })}
            <Input
              {id}
              aria-describedby={describedby}
              mono
              bind:value={prefs.sessionFilter}
              placeholder="-is:children -is:empty"
              spellcheck="false"
            />
          {/snippet}
        </Field>
      </div>
    </SettingsPanel>
    <SettingsPanel summary="chat windows">
      {@render toggle(
        'deskLeft',
        'zen desk on the left',
        'a session full screen keeps the chat on the left and what it makes on a desk to its right. turn this on to swap them.',
      )}
      {@render toggle(
        'collapseTraces',
        'collapse traces',
        'thinking, reads, edits and the progress of a running turn stay folded into one line. click a line to open it.',
      )}
      {@render toggle(
        'showHonchoRecall',
        'Honcho observations',
        'show the memories Honcho supplied for each reply.',
      )}
      {@render toggle(
        'compactBars',
        'compact title bars',
        "windows and tabs get a thin bar. a chat's artifacts, jobs and the rest move into its composer.",
      )}
      {@render toggle(
        'compactComposer',
        'compact composer',
        "a chat's model and context move up to its title bar. with compact title bars too, the composer stays on one line until you click into it.",
      )}
      <div class="row">
        <Field
          label="model names"
          help="how models and reasoning levels read: by id, or by catalog name."
        >
          {#snippet control()}
            <div class="fit">
              <Segmented
                label="model names"
                options={modelNameOptions}
                bind:value={prefs.modelNames}
              />
            </div>
          {/snippet}
        </Field>
      </div>
      {@render toggle(
        'closeNotes',
        'close notes on send',
        'sent notes close right away instead of staying on the canvas until dismissed.',
      )}
    </SettingsPanel>
  {/if}

  {#if section === 'appearance'}
    <p class="credit">
      colours from <a
        href="https://madoromi.moonwit.ch/"
        target="_blank"
        rel="noopener noreferrer"
      >
        madoromi 微睡
      </a>
      by
      <a
        href="https://bsky.app/profile/personhood.removal.surgery"
        target="_blank"
        rel="noopener noreferrer"
      >
        samhain
      </a>, inks of pilot iroshizuku
    </p>
  {/if}
</SettingsPane>

<style>
  h3 {
    margin: 0;
    font-size: calc(var(--type-lg) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  .group {
    display: grid;
    gap: var(--space-5);
  }
  .heading {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-5);
    max-width: 520px;
  }
  .note {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .metrics {
    margin-top: var(--space-3);
    overflow-wrap: anywhere;
  }
  .error {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
    margin: 0;
    color: var(--danger);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  /* A switch row: label and help on the left, the switch at the end of a 520px line. */
  .row {
    max-width: 520px;
  }
  .row-text {
    max-width: 520px;
  }
  .row-text :global(.input) {
    max-width: 320px;
  }
  .slider-field {
    max-width: 360px;
  }
  .paces {
    display: grid;
    gap: var(--space-1);
    margin: var(--space-3) 0 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .paces div {
    display: flex;
    gap: var(--space-3);
  }
  .paces dt {
    min-width: 6ch;
    color: var(--text);
    font-weight: var(--weight-medium);
  }
  .paces dd {
    margin: 0;
  }
  .fit {
    display: flex;
    min-width: 0;
    overflow-x: auto;
  }
  .slider-row {
    display: grid;
    grid-template-columns: 1fr auto;
    align-items: center;
    gap: var(--space-5);
  }
  .slider-row output {
    min-width: 4ch;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    text-align: end;
  }
  .slider {
    --v: 50%;
    width: 100%;
    height: 20px;
    margin: 0;
    background: none;
    cursor: pointer;
    appearance: none;
  }
  .slider::-webkit-slider-runnable-track {
    height: 4px;
    background: linear-gradient(
      to right,
      var(--accent) var(--v),
      var(--edge) var(--v)
    );
    border-radius: 2px;
  }
  .slider::-moz-range-track {
    height: 4px;
    background: var(--edge);
    border-radius: 2px;
  }
  .slider::-moz-range-progress {
    height: 4px;
    background: var(--accent);
    border-radius: 2px;
  }
  .slider::-webkit-slider-thumb {
    width: 16px;
    height: 16px;
    margin-top: -6px;
    background: #fff;
    border-radius: 50%;
    box-shadow:
      0 0 0 0.5px rgb(0 0 0 / 0.2),
      0 1px 3px rgb(0 0 0 / 0.3);
    transition: transform var(--dur-quick) var(--ease-out);
    appearance: none;
  }
  .slider::-moz-range-thumb {
    width: 16px;
    height: 16px;
    background: #fff;
    border: 0;
    border-radius: 50%;
    box-shadow:
      0 0 0 0.5px rgb(0 0 0 / 0.2),
      0 1px 3px rgb(0 0 0 / 0.3);
  }
  .slider:active::-webkit-slider-thumb {
    transform: scale(1.12);
  }
  .slider:focus-visible {
    outline: none;
  }
  .slider:focus-visible::-webkit-slider-thumb {
    outline: var(--ring);
    outline-offset: 2px;
  }
  .slider:focus-visible::-moz-range-thumb {
    outline: var(--ring);
    outline-offset: 2px;
  }
  /* Theme and season choices are radio cards: raised, and ringed in the accent when chosen. */
  .themes,
  .seasons {
    display: grid;
    gap: var(--space-4);
    max-width: 520px;
  }
  .themes {
    grid-template-columns: repeat(3, 1fr);
  }
  .seasons {
    grid-template-columns: repeat(4, 1fr);
  }
  .themes button,
  .seasons button {
    display: flex;
    flex-direction: column;
    align-items: center;
    min-width: 0;
    color: var(--text);
    font: inherit;
    background: var(--raised);
    border: 0;
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
    cursor: pointer;
    transition:
      box-shadow var(--dur-quick) ease,
      transform var(--dur-quick) var(--ease-out);
  }
  .themes button:active,
  .seasons button:active,
  .preset:active {
    transform: var(--press);
  }
  /* The label's ink sits as far from the bottom as the preview from the other edges. */
  .themes button {
    gap: var(--space-3);
    padding: var(--space-3) var(--space-3) var(--space-2);
  }
  .themes button[aria-checked='true'],
  .seasons button[aria-pressed='true'] {
    box-shadow: inset 0 0 0 1.5px var(--accent);
  }
  /* Small pictures of each theme, drawn in its own colours: a window on its ground. */
  .preview {
    display: flex;
    width: 100%;
    height: 38px;
    overflow: hidden;
    border-radius: var(--r-sm);
  }
  .half {
    flex: 1;
    padding: 8px 0 0 8px;
    background: var(--bg);
  }
  .half + .half {
    padding-left: 0;
  }
  .window {
    display: grid;
    align-content: start;
    gap: 4px;
    height: 100%;
    padding: 6px;
    background: color-mix(in oklab, var(--bg), #fff 78%);
    border-radius: var(--r-xs) 0 0 0;
  }
  .half[data-mode='dark'] .window {
    background: color-mix(in oklab, var(--bg), var(--ink) 7%);
  }
  .half + .half .window {
    border-radius: 0;
  }
  .line {
    height: 3px;
    background: var(--ink);
    border-radius: 2px;
    opacity: 0.5;
  }
  .line.short {
    width: 55%;
    background: var(--tint);
    opacity: 1;
  }
  /* A season is shown in its own ground, ink and accent. */
  .seasons button {
    justify-content: center;
    gap: var(--space-1);
    padding: 9px var(--space-3) 10px;
    color: var(--ink);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.3;
    background: var(--bg);
  }
  .kanji {
    color: var(--tint);
    font-family: var(--face);
    font-size: calc(var(--type-2xl) * var(--ui-scale));
    line-height: 1.2;
  }
  .presets {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-4);
  }
  .preset {
    width: 24px;
    height: 24px;
    padding: 0;
    background: var(--swatch);
    border: 0;
    border-radius: 50%;
    box-shadow: inset 0 0 0 1px
      color-mix(in oklab, var(--text) 12%, transparent);
    cursor: pointer;
    transition:
      box-shadow var(--dur-quick) ease,
      transform var(--dur-quick) var(--ease-out);
  }
  .preset[aria-pressed='true'] {
    box-shadow:
      0 0 0 2px var(--surface),
      0 0 0 3.5px var(--accent);
  }
  .colors {
    display: grid;
    gap: var(--space-4);
    max-width: 360px;
  }
  .color {
    display: grid;
    grid-template-columns: 1fr auto 96px;
    align-items: center;
    gap: var(--space-4);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .pick {
    position: relative;
    width: 24px;
    height: 24px;
    overflow: hidden;
    background: var(--swatch);
    border-radius: var(--r-sm);
    box-shadow: inset 0 0 0 1px
      color-mix(in oklab, var(--text) 12%, transparent);
  }
  /* The native colour well is invisible over the swatch; it only opens the picker. */
  .pick input {
    position: absolute;
    inset: -8px;
    width: 40px;
    height: 40px;
    padding: 0;
    background: none;
    border: 0;
    opacity: 0;
    cursor: pointer;
    appearance: none;
  }
  .pick:has(:focus-visible) {
    outline: var(--ring);
    outline-offset: var(--ring-offset);
  }
  .font {
    display: grid;
    gap: var(--space-3);
    max-width: 320px;
  }
  /* A font row is drawn in its own face: the family, then a sample. */
  .font .body {
    display: grid;
    flex: 1;
    min-width: 0;
  }
  .font .title,
  .font .desc {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  /* The family's name and sample both in its own face and in --text, large
     enough to tell faces apart; only a note about its state is quiet. */
  .font .face .title {
    font-size: calc(var(--type-xl) * var(--ui-scale));
    line-height: 1.35;
  }
  .font .face .desc {
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .font .desc {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .font .face .desc:not(.quiet) {
    color: var(--text);
  }
  .font .face .desc.quiet {
    font-family: var(--sans);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .font .meta {
    margin-inline-start: auto;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  /* The preview beside the list: the family as albedo would draw prose or code. */
  .specimen {
    display: grid;
    gap: var(--space-5);
  }
  .specimen header {
    display: grid;
    gap: var(--space-1);
  }
  .specimen .name {
    font-size: calc(var(--type-2xl) * var(--ui-scale));
    line-height: 1.25;
  }
  .specimen .source {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .glance {
    margin: 0;
    font-size: calc(var(--type-lg) * var(--canvas-scale));
  }
  .prose {
    font-size: calc(var(--type-xl) * var(--canvas-scale));
    line-height: 1.55;
  }
  .prose h4 {
    margin: 0 0 var(--space-3);
    font-size: 1em;
    font-weight: var(--weight-strong);
  }
  .prose p,
  .prose ul {
    margin: 0 0 var(--space-3);
  }
  .prose ul {
    padding-inline-start: 1.2em;
  }
  .prose code {
    padding: 0.1em 0.35em;
    font-family: var(--mono);
    font-size: 0.85em;
    background: var(--field);
    border-radius: var(--r-xs);
  }
  .code {
    margin: 0;
    padding: var(--space-5) var(--space-6);
    overflow: hidden;
    color: var(--code-text);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.6;
    background: var(--well);
    border-radius: var(--r-lg);
    box-shadow: var(--sunk);
  }
  .code code {
    font: inherit;
  }
  .code .c {
    color: var(--code-comment);
  }
  .code .k {
    color: var(--code-keyword);
  }
  .code .s {
    color: var(--code-string);
  }
  .code .n {
    color: var(--code-number);
  }
  .code .f {
    color: var(--code-function);
  }
  .sample {
    margin: 0;
    overflow: hidden;
    color: var(--muted);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-4);
  }
  .credit {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .credit a {
    color: var(--accent);
    text-decoration: underline;
    text-decoration-color: color-mix(in oklab, var(--accent) 40%, transparent);
    text-underline-offset: 2px;
  }
  @media (prefers-reduced-motion: reduce) {
    .themes button,
    .seasons button,
    .preset,
    .slider::-webkit-slider-thumb {
      transition: none;
    }
    .themes button:active,
    .seasons button:active,
    .preset:active {
      transform: none;
    }
  }
</style>
