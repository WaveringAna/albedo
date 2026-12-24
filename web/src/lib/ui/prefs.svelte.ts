// Client preferences, kept in this browser. The theme follows the system
// unless chosen. Each mode has three seeds, semantic colours and a contrast;
// theme.ts derives every colour role from them. index.html applies the saved
// choice before the first paint, and this keeps <html> in step afterwards.
// Text sizes work the same way: this sets type.ts's --ui-scale and --canvas-scale.

import { fontsInUse, readSources } from './foundation/font-catalog';
import { restoreFonts } from './foundation/font-store';
import { FONT_FALLBACK, fontStack } from './foundation/fonts';
import { themeVariables } from './foundation/theme';
import {
  DEFAULT_SESSION_FILTER,
  readSessionFilter,
} from '../api/session-filter';
import {
  readText,
  TEXT_DEFAULTS,
  textScales,
  type Text,
} from './foundation/type';

export { FONT_FALLBACK, fontStack };

export type Theme = 'system' | 'light' | 'dark';
export type ModelNames = 'ids' | 'lowercase' | 'names';
export const MODEL_NAMES: ModelNames[] = ['ids', 'lowercase', 'names'];
export const KEPT_BOARDS_MIN = 1;
export const KEPT_BOARDS_MAX = 6;
export const KEPT_BOARDS_DEFAULT = 3;
export type Mode = 'light' | 'dark';

export interface Palette {
  accent: string;
  background: string;
  foreground: string;
  added: string;
  danger: string;
  /** Null keeps the speaker colour derived from the accent. */
  you: string | null;
  /** 0 to 100: how far surfaces and secondary text step from the ground. */
  contrast: number;
}

// The colours are madoromi's (https://madoromi.moonwit.ch/, MPL-2.0, by
// samhain): Pilot iroshizuku inks on paper. Each season is a ground (kami),
// an ink (sumi) and wisteria (fuji) for its accent, by day and by night.
export const SEASONS: {
  id: string;
  kanji: string;
  label: string;
  light: Pick<Palette, 'accent' | 'background' | 'foreground'>;
  dark: Pick<Palette, 'accent' | 'background' | 'foreground'>;
}[] = [
  {
    id: 'haru',
    kanji: '春',
    label: 'spring',
    light: { accent: '#6928bd', background: '#f6eff8', foreground: '#584a5c' },
    dark: { accent: '#ddb3ff', background: '#241c26', foreground: '#e1d1e7' },
  },
  {
    id: 'natsu',
    kanji: '夏',
    label: 'summer',
    light: { accent: '#6526b9', background: '#e9f4f8', foreground: '#3b545e' },
    dark: { accent: '#aea8ff', background: '#132227', foreground: '#c0dde8' },
  },
  {
    id: 'aki',
    kanji: '秋',
    label: 'autumn',
    light: { accent: '#581ca7', background: '#f8f0e9', foreground: '#5d4c3c' },
    dark: { accent: '#d3a1ff', background: '#271d14', foreground: '#e8d3c1' },
  },
  {
    id: 'fuyu',
    kanji: '冬',
    label: 'winter',
    light: { accent: '#5e21b0', background: '#f0f1f8', foreground: '#4a4e63' },
    dark: { accent: '#bbb8ff', background: '#1c1e2a', foreground: '#d2d6eb' },
  },
];

export const DEFAULTS: Record<Mode, Palette> = {
  light: {
    ...SEASONS[0].light,
    added: '#5e8933',
    danger: '#ce2700',
    you: null,
    contrast: 45,
  },
  dark: {
    ...SEASONS[0].dark,
    added: '#c1dd4a',
    danger: '#ff8b79',
    you: null,
    contrast: 50,
  },
};

/** Quick picks for the accent: madoromi's spring inks, by day and by night. */
export const ACCENTS: {
  id: string;
  label: string;
  light: string;
  dark: string;
}[] = [
  { id: 'fuji', label: 'fuji 藤', light: '#6928bd', dark: '#ddb3ff' },
  { id: 'sakura', label: 'sakura 桜', light: '#aa6e89', dark: '#ffc5da' },
  { id: 'botan', label: 'botan 牡丹', light: '#b25d9d', dark: '#fe8dc0' },
  { id: 'sora', label: 'sora 空', light: '#008bae', dark: '#88d9eb' },
  { id: 'tokiwa', label: 'tokiwa 常磐', light: '#009162', dark: '#7bd6b6' },
  { id: 'kaki', label: 'kaki 柿', light: '#fd5217', dark: '#ffbb74' },
];

const STORAGE_KEY = 'albedo.prefs.v4';
// Also kept in a cookie, which is shared by every port on this host, so the
// dev server and `albedo web` (and each new port it picks) open with the same
// look. The cookie wins when both exist; `albedo web` never forwards it.
const COOKIE = 'albedo_prefs';
const EARLIER_KEYS = ['albedo.prefs.v3', 'albedo.prefs.v2', 'albedo.prefs.v1'];
const HEX = /^#[0-9a-f]{6}$/i;

/** Font families as typed, or empty for the default stack. */
export interface Fonts {
  ui: string;
  code: string;
  /**
   * The Bunny Fonts id of each family added from the catalogue, by family
   * name, so another origin (another `albedo web` port) can download a family
   * the fields use. Only the fields' families are saved.
   */
  sources: Record<string, string>;
}

interface Saved {
  theme: Theme;
  dots: boolean;
  /** Whether a narrow screen gets the canvas rather than one chat at a time. */
  canvasOnPhone: boolean;
  /** Whether a new board starts as tiles rather than a canvas. */
  tiledBoards: boolean;
  /** Whether moving the pointer into a tiled window selects it. */
  focusOnHover: boolean;
  /** Whether the sessions sit on the right, and search and settings on the left. */
  sidebarRight: boolean;
  /** The filter tokens a session list starts from while its search is empty, such as `-is:children -is:empty`. */
  sessionFilter: string;
  /** Whether zen mode's desk sits left of its chat rather than right. */
  deskLeft: boolean;
  /** Whether windows have 24px title bars, a chat's chips moved under its composer. */
  compactBars: boolean;
  /** Whether a chat's model and context sit in its title bar, or with compact bars, the composer rests on one line. */
  compactComposer: boolean;
  /** How models and reasoning levels read: by id, or by catalog name as written or lowercased. */
  modelNames: ModelNames;
  /** Whether notes close as soon as they are sent instead of staying faded. */
  closeNotes: boolean;
  /** Whether diffs and files wrap long lines instead of scrolling sideways. */
  wrapCode: boolean;
  /** Whether thinking, tools and mid-turn prose start folded. */
  collapseTraces: boolean;
  showHonchoRecall: boolean;
  /** Whether a busy session's face animates rather than holding still. */
  animateFaces: boolean;
  /** Whether a focused terminal's cursor blinks. */
  blinkCursor: boolean;
  /** How many open boards keep their windows parked across switches (active included). */
  keptBoards: number;
  /** Which sidebars are folded, by surface name ('settings', 'review'). */
  folded: Record<string, boolean>;
  palettes: Record<Mode, Palette>;
  fonts: Fonts;
  text: Text;
}

function readFolded(value: unknown): Record<string, boolean> {
  if (!isRecord(value)) return {};
  return Object.fromEntries(
    Object.entries(value).filter(([, folded]) => typeof folded === 'boolean'),
  ) as Record<string, boolean>;
}

function readFonts(value: unknown): Fonts {
  const given = (
    value && typeof value === 'object' ? value : {}
  ) as Partial<Fonts>;
  const text = (key: 'ui' | 'code') =>
    typeof given[key] === 'string' ? given[key].slice(0, 200) : '';
  const ui = text('ui');
  const code = text('code');
  return { ui, code, sources: readSources(given.sources, [ui, code]) };
}

function readCookie(): unknown {
  const found = document.cookie
    .split('; ')
    .find((part) => part.startsWith(`${COOKIE}=`));
  return found
    ? JSON.parse(decodeURIComponent(found.slice(COOKIE.length + 1)))
    : null;
}

export function readModelNames(value: unknown): ModelNames {
  return MODEL_NAMES.find((names) => names === value) ?? 'names';
}

export function readKeptBoards(value: unknown): number {
  if (typeof value !== 'number' || !Number.isFinite(value))
    return KEPT_BOARDS_DEFAULT;
  return Math.max(
    KEPT_BOARDS_MIN,
    Math.min(KEPT_BOARDS_MAX, Math.round(value)),
  );
}

/** A palette from untrusted JSON: known fields with valid values, the rest from the defaults. */
export function readPalette(value: unknown, mode: Mode): Palette {
  const given = (
    value && typeof value === 'object' ? value : {}
  ) as Partial<Palette>;
  const color = (
    key: 'accent' | 'background' | 'foreground' | 'added' | 'danger',
  ) =>
    typeof given[key] === 'string' && HEX.test(given[key])
      ? given[key].toLowerCase()
      : DEFAULTS[mode][key];
  const contrast =
    typeof given.contrast === 'number' &&
    given.contrast >= 0 &&
    given.contrast <= 100
      ? Math.round(given.contrast)
      : DEFAULTS[mode].contrast;
  const you =
    typeof given.you === 'string' && HEX.test(given.you)
      ? given.you.toLowerCase()
      : null;
  return {
    accent: color('accent'),
    background: color('background'),
    foreground: color('foreground'),
    added: color('added'),
    danger: color('danger'),
    you,
    contrast,
  };
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null;
}

function readTheme(value: unknown): Theme {
  return value === 'light' || value === 'dark' || value === 'system'
    ? value
    : 'system';
}

function load(): Saved {
  const fallback: Saved = {
    theme: 'system',
    dots: true,
    canvasOnPhone: false,
    tiledBoards: false,
    focusOnHover: false,
    sidebarRight: false,
    sessionFilter: DEFAULT_SESSION_FILTER,
    deskLeft: false,
    compactBars: false,
    compactComposer: false,
    modelNames: 'names',
    closeNotes: false,
    wrapCode: false,
    collapseTraces: false,
    showHonchoRecall: false,
    animateFaces: true,
    blinkCursor: true,
    keptBoards: KEPT_BOARDS_DEFAULT,
    folded: {},
    palettes: { ...DEFAULTS },
    fonts: { ui: '', code: '', sources: {} },
    text: { ...TEXT_DEFAULTS },
  };
  try {
    const saved: unknown =
      readCookie() ?? JSON.parse(localStorage.getItem(STORAGE_KEY) ?? 'null');
    if (isRecord(saved)) {
      const palettes = isRecord(saved.palettes) ? saved.palettes : undefined;
      return {
        theme: readTheme(saved.theme),
        dots: saved.dots !== false,
        canvasOnPhone: saved.canvasOnPhone === true,
        tiledBoards: saved.tiledBoards === true,
        focusOnHover: saved.focusOnHover === true,
        sidebarRight: saved.sidebarRight === true,
        sessionFilter: readSessionFilter(saved.sessionFilter),
        deskLeft: saved.deskLeft === true,
        compactBars: saved.compactBars === true,
        compactComposer: saved.compactComposer === true,
        modelNames: readModelNames(saved.modelNames),
        closeNotes: saved.closeNotes === true,
        wrapCode: saved.wrapCode === true,
        collapseTraces: saved.collapseTraces === true,
        showHonchoRecall: saved.showHonchoRecall === true,
        animateFaces: saved.animateFaces !== false,
        blinkCursor: saved.blinkCursor !== false,
        keptBoards: readKeptBoards(saved.keptBoards),
        folded: readFolded(saved.folded),
        palettes: {
          light: readPalette(palettes?.light, 'light'),
          dark: readPalette(palettes?.dark, 'dark'),
        },
        fonts: readFonts(saved.fonts),
        text: readText(saved.text),
      };
    }
    // Earlier versions' theme and dots carry over; their colours give way to madoromi.
    for (const key of EARLIER_KEYS) {
      const earlier: unknown = JSON.parse(localStorage.getItem(key) ?? 'null');
      localStorage.removeItem(key);
      if (isRecord(earlier))
        return {
          ...fallback,
          theme: readTheme(earlier.theme),
          dots: earlier.dots !== false,
        };
    }
  } catch {}
  return fallback;
}

/** The seeds and every colour role theme.ts derives from them, as custom properties. */
function themeProperties(palette: Palette, mode: Mode): Record<string, string> {
  return {
    '--seed-accent': palette.accent,
    '--seed-bg': palette.background,
    '--seed-fg': palette.foreground,
    '--contrast': String(palette.contrast / 100),
    ...themeVariables(palette, mode),
  };
}

class Prefs {
  #saved = load();
  theme = $state<Theme>(this.#saved.theme);
  dots = $state(this.#saved.dots);
  canvasOnPhone = $state(this.#saved.canvasOnPhone);
  tiledBoards = $state(this.#saved.tiledBoards);
  focusOnHover = $state(this.#saved.focusOnHover);
  sidebarRight = $state(this.#saved.sidebarRight);
  sessionFilter = $state(this.#saved.sessionFilter);
  deskLeft = $state(this.#saved.deskLeft);
  compactBars = $state(this.#saved.compactBars);
  compactComposer = $state(this.#saved.compactComposer);
  modelNames = $state<ModelNames>(this.#saved.modelNames);
  closeNotes = $state(this.#saved.closeNotes);
  wrapCode = $state(this.#saved.wrapCode);
  collapseTraces = $state(this.#saved.collapseTraces);
  showHonchoRecall = $state(this.#saved.showHonchoRecall);
  animateFaces = $state(this.#saved.animateFaces);
  blinkCursor = $state(this.#saved.blinkCursor);
  keptBoards = $state(this.#saved.keptBoards);
  folded = $state<Record<string, boolean>>(this.#saved.folded);
  palettes = $state<Record<Mode, Palette>>(this.#saved.palettes);
  fonts = $state<Fonts>(this.#saved.fonts);
  text = $state<Text>(this.#saved.text);
  #systemDark = $state(matchMedia('(prefers-color-scheme: dark)').matches);
  resolved = $derived<Mode>(
    this.theme === 'system'
      ? this.#systemDark
        ? 'dark'
        : 'light'
      : this.theme,
  );

  constructor() {
    // Not awaited: the first paint never waits for an added font.
    void restoreFonts(fontsInUse(this.#saved.fonts));
    matchMedia('(prefers-color-scheme: dark)').addEventListener(
      'change',
      (event) => (this.#systemDark = event.matches),
    );
    $effect.root(() => {
      $effect(() => {
        const root = document.documentElement;
        root.dataset.theme = this.resolved;
        root.dataset.sidebar = this.sidebarRight ? 'right' : 'left';
        for (const [name, value] of Object.entries(
          themeProperties(this.palettes[this.resolved], this.resolved),
        )) {
          if (value) root.style.setProperty(name, value);
          else root.style.removeProperty(name);
        }
        for (const [name, typed, fallback] of [
          ['--sans', this.fonts.ui, FONT_FALLBACK.ui],
          ['--mono', this.fonts.code, FONT_FALLBACK.code],
        ] as const) {
          const stack = fontStack(typed, fallback);
          if (stack) root.style.setProperty(name, stack);
          else root.style.removeProperty(name);
        }
        for (const [name, value] of Object.entries(textScales(this.text)))
          root.style.setProperty(name, value);
        const saved = JSON.stringify({
          theme: this.theme,
          dots: this.dots,
          canvasOnPhone: this.canvasOnPhone,
          tiledBoards: this.tiledBoards,
          focusOnHover: this.focusOnHover,
          sidebarRight: this.sidebarRight,
          sessionFilter: this.sessionFilter,
          deskLeft: this.deskLeft,
          compactBars: this.compactBars,
          compactComposer: this.compactComposer,
          modelNames: this.modelNames,
          closeNotes: this.closeNotes,
          wrapCode: this.wrapCode,
          collapseTraces: this.collapseTraces,
          showHonchoRecall: this.showHonchoRecall,
          animateFaces: this.animateFaces,
          blinkCursor: this.blinkCursor,
          keptBoards: this.keptBoards,
          folded: this.folded,
          palettes: this.palettes,
          fonts: {
            ui: this.fonts.ui,
            code: this.fonts.code,
            sources: Object.fromEntries(
              fontsInUse(this.fonts).map(({ family, id }) => [family, id]),
            ),
          },
          text: this.text,
        });
        localStorage.setItem(STORAGE_KEY, saved);
        document.cookie = `${COOKIE}=${encodeURIComponent(saved)}; path=/; max-age=31536000; samesite=strict`;
      });
    });
  }

  reset(mode: Mode) {
    this.palettes[mode] = { ...DEFAULTS[mode] };
  }

  /** A season changes the seeds, keeping custom semantic colours and contrast. */
  season(id: string) {
    const season = SEASONS.find((candidate) => candidate.id === id);
    if (!season) return;
    this.palettes = {
      light: { ...this.palettes.light, ...season.light },
      dark: { ...this.palettes.dark, ...season.dark },
    };
  }
}

export const prefs = new Prefs();
