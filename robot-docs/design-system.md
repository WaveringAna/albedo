# Design system

The web client is built from one design system: colour roles that hold their
contrast in every palette, one set of scales, and parts that already handle
their states, keys and focus. Building with it keeps every screen feeling like
one app, and most new UI is a composition of parts that exist. This page shows
where it lives, how to build with it and how to grow it.

## Open the guide

[`web/design`](../web/design/index.html) is the guide: every part with its
states, keys, accessibility notes and source, the foundations behind them, and
flows that show parts working together (a turn, settings, pairing a device). Its
examples are the client's own components, imported from
[`ui/parts`](../web/src/lib/ui/parts) and the screens that use them (the chat,
the composer, the rail, settings, the palette), so they cannot drift from the
client. Serve it and open the address it prints:

```sh
npm --prefix web run dev:design
```

The top bar switches light and dark and tries any palette. It sets the client's
own preferences ([`prefs.svelte.ts`](../web/src/lib/ui/prefs.svelte.ts)), so the
guide is painted by the same theme engine and [`app.css`](../web/src/app.css) as
the client. Open the page for the part you are touching and keep it beside the
screen you change.

`npm --prefix web run build:design` writes the guide to `web/dist-design`, a
folder of relative paths that any static host serves.

### How the guide is built

- [`index.html`](../web/design/index.html) is a second Vite entry, built by
  `vite --mode design` ([`vite.config.ts`](../web/vite.config.ts)). Its
  navigation, prose and page structure are the plain modules beside it
  (`shell.js`, `pages.js` and the `p-*.js` pages).
- A page names its live examples in `live` and marks where each goes with
  `live(name)` from [`kit.js`](../web/design/kit.js). The shell mounts them with
  Svelte. Each is a component in [`web/design/live`](../web/design/live) that
  imports the real part.
- Components that read the daemon get it from
  [`fixtures`](../web/design/fixtures):
  [`daemon.ts`](../web/design/fixtures/daemon.ts) installs a transport through
  the client's own seam ([`api/transport.ts`](../web/src/lib/api/transport.ts))
  that answers from typed fixture data. Nothing leaves the page. A path no
  fixture answers comes back 404 and is listed in `unanswered`.
- [`static.css`](../web/design/static.css) and
  [`docs.css`](../web/design/docs.css) draw the guide itself and the patterns
  with no part yet. Both sit in an `@scope` that stops at a live example, so
  they never restyle a real component.
- `npm --prefix web run check` type-checks the live examples and fixtures
  against the parts and the API, lints them, and builds the guide.
- A page's accessibility notes are the spec for the components it shows. When a
  note and a component disagree, fix the component.
  [`a11y.test.mjs`](../web/scripts/tests/ui/a11y.test.mjs) renders those
  components and checks the roles and names the notes promise.

## Build with parts

Compose screens from the parts in [`ui/parts`](../web/src/lib/ui/parts):

- [`Button`](../web/src/lib/ui/parts/Button.svelte): primary, default, ghost and
  danger, in three sizes, as a toggle with `pressed`, busy, or as a link with
  `href`.
- [`Field`](../web/src/lib/ui/parts/Field.svelte): a label, the control, help
  and an error, wired with `aria-describedby`.
- [`Input`](../web/src/lib/ui/parts/Input.svelte),
  [`Textarea`](../web/src/lib/ui/parts/Textarea.svelte) (with a one-line
  `compact` size, and ⌘↵ submitting its form),
  [`Select`](../web/src/lib/ui/parts/Select.svelte) and
  [`InputGroup`](../web/src/lib/ui/parts/InputGroup.svelte) for a field with an
  icon, an addon or a button inside.
- [`Combobox`](../web/src/lib/ui/parts/Combobox.svelte): a field that suggests,
  with labelled groups, rows drawn by a snippet and an optional preview pane.
- [`Checkbox`](../web/src/lib/ui/parts/Checkbox.svelte) for a setting saved with
  its form, [`Switch`](../web/src/lib/ui/parts/Switch.svelte) for one that
  applies at once, and [`Segmented`](../web/src/lib/ui/parts/Segmented.svelte)
  for a few choices on one track, or
  [`ChoiceCards`](../web/src/lib/ui/parts/ChoiceCards.svelte) when each needs a
  sentence.
- [`Dialog`](../web/src/lib/ui/parts/Dialog.svelte): a modal with a header, body
  and footer, a sheet on a phone or `fullscreen`.
- [`Sidebar`](../web/src/lib/ui/parts/Sidebar.svelte) and
  [`SidebarToggle`](../web/src/lib/ui/parts/SidebarToggle.svelte): a side list
  that folds to icons or away, remembers its state and floats over narrow
  windows.
- [`Badge`](../web/src/lib/ui/parts/Badge.svelte) for a count, a state or a tag,
  and [`Icon`](../web/src/lib/ui/foundation/Icon.svelte) for the hand-drawn
  icons.
- [`Separator`](../web/src/lib/ui/parts/Separator.svelte): a wavy line with a
  word in it, for the one place in a list the reader looks for.
- [`Loading`](../web/src/lib/ui/parts/Loading.svelte): a named wait, under the
  rows that have arrived or filling an area that has none. A static clock keeps
  a slow provider from driving continuous animation.
- [`Toast`](../web/src/lib/ui/parts/Toast.svelte) for news that does not need
  you, with one action and a close button.
- For numbers: [`StatTile`](../web/src/lib/ui/parts/StatTile.svelte),
  [`BarList`](../web/src/lib/ui/parts/BarList.svelte),
  [`CalendarHeatmap`](../web/src/lib/ui/parts/CalendarHeatmap.svelte),
  [`Punchcard`](../web/src/lib/ui/parts/Punchcard.svelte) and
  [`HourBars`](../web/src/lib/ui/parts/HourBars.svelte), and
  [`ProgressBar`](../web/src/lib/ui/parts/ProgressBar.svelte) for how far
  something long has got.
- For a story: [`Story`](../web/src/lib/ui/parts/Story.svelte) with
  [`StoryCard`](../web/src/lib/ui/parts/StoryCard.svelte),
  [`CountUp`](../web/src/lib/ui/parts/CountUp.svelte) and
  [`Confetti`](../web/src/lib/ui/parts/Confetti.svelte), and
  [`ShareCard`](../web/src/lib/ui/parts/ShareCard.svelte) for a picture of it to
  post.

## Draw icons

Each icon is one hand-drawn SVG in [`web/design/icons`](../web/design/icons), on
a 24 grid with strokes only. [`web/scripts/icons.mjs`](../web/scripts/icons.mjs)
generates the client's [`icons.ts`](../web/src/lib/ui/foundation/icons.ts) from
them, which the guide reads too. Add or change an icon there and regenerate:

```sh
npm --prefix web run generate
```

The gate runs `generate:check`, which names the command when the output is out
of date.

## Grow the system

When a screen needs something the parts do not have yet, add it to the system
first, then build the screen from it. The next person then finds it ready.

1. Find the closest page in the guide and the closest part. A new size, state or
   option on an existing part is often all a screen needs.
2. Build the new kind of control as a part in
   [`ui/parts`](../web/src/lib/ui/parts) with the roles and scales. Take its
   state from ARIA attributes and open the file with a short comment saying what
   it is and the one rule that matters.
3. In the same commit, give it a guide page: an example in
   [`web/design/live`](../web/design/live) that imports the part, and a page in
   the matching `p-*.js` file with its states, keys and accessibility notes. A
   pattern the guide drew in its own markup moves to the part's example.
4. Build the screen from the part.

The font picker grew this way: the guide's combobox became the `Combobox` part,
and the appearance settings compose it with a preview of each font.

## Check the screen

Open the changed screen beside its guide page, in light and dark, wide and at
phone width. Then:

- Paste [`audit.js`](../web/design/audit.js) into the page's console. It lists
  controls still wearing the browser's look, component styles that reach the
  whole app, outlined cards, text off the type scale and content spilling out of
  its box.
- Measure what the eye sees, the ink: peers sit one equal gap apart, a
  container's content keeps an equal inset on every side, and each row, card or
  toolbar carries at most one heavy thing.

## Colour roles

[`theme.ts`](../web/src/lib/ui/foundation/theme.ts) turns a palette's ground,
ink and accent seeds and its contrast into every colour role. It solves text
roles against the surfaces they sit on: `--text` to 7:1, `--muted` to 4.5:1, and
`--faint`, `--edge` and `--focus` to 3:1. The speaker colours (`--agent`,
`--you`, `--subagent`, `--peer`) and the semantic colours are held to 4.5:1.
[`prefs.svelte.ts`](../web/src/lib/ui/prefs.svelte.ts) sets the roles on
`<html>` whenever the palette or mode changes, and
[`first-paint.ts`](../web/src/first-paint.ts) sets them from the saved palette
before the first paint. [`app.css`](../web/src/app.css) holds the default
palette's roles for a page with no saved palette.

Read roles, never seeds or fixed colours, in new code:

- Surfaces, back to front: `--ground`, `--rail`, `--surface` (windows and
  panels), `--raised` (cards, menus, buttons, fields), `--field` (tracks and
  fills inside raised things) and `--well` (code and output).
- Ink: `--text`, `--muted` (second lines, placeholders, times), `--faint`
  (icons, disabled things, decoration), `--edge` (the boundary of a control you
  must find) and `--line` (separators).
- Accent: `--accent` (words and fills), `--accent-soft` (selected rows and
  chips), `--on-accent` (words on an accent fill), `--tint` (bubbles and
  questions) and `--focus`.
- State: `--success`, `--warning` and `--danger`, each with a `-soft` ground.

The names from before the roles (`--bg`, `--bubble`, `--selected`,
`--focus-ring`, `--added`, `--shadow`, `--shadow-raised` and `--shadow-lg`) stay
in `app.css` as aliases for code that has not moved yet. New code reads the
roles.

## Scales

`app.css` defines each scale once:

- Space: `--space-1` to `--space-9` (2, 4, 6, 8, 12, 16, 24, 32 and 48px).
- Corners: `--r-xs` 4, `--r-sm` 6, `--r-md` 8, `--r-lg` 12, `--r-xl` 16 and
  `--r-full`. An inner corner is its outer corner less the padding between them.
- Control heights: `--h-xs` 20, `--h-sm` 24, `--h-md` 32 and `--h-lg` 40. A
  coarse pointer takes the next step up. Forms and panes use md; toolbars and
  the composer use sm.
- Motion: `--dur-quick` 100ms for feedback, `--dur-base` 160ms for what opens
  and `--dur-slow` 240ms for what takes the screen, with `--ease-out`,
  `--ease-in-out` and `--ease-drawer`.
- Type: the eight sizes, the one display size and three weights in
  [Text sizes and weights](web.md#text-sizes-and-weights).

## Elevation

Raised things are lighter than what holds them and rest on a soft shadow. Sunk
things are darker. Give each element one of shadow or tint, so its edge comes
from light rather than a border. Use `--rise` for buttons and cards, `--float`
for menus and popovers, `--overlay` for dialogs, `--window` for windows and
`--sunk` for fields and wells. In the dark theme the floating shadows carry a
faint light edge instead, because a dark shadow does not show there.

## Habits for components

- Draw states from ARIA attributes (`aria-pressed`, `aria-selected`,
  `aria-current`, `aria-expanded`, `aria-invalid`, `aria-busy`), so a part looks
  selected exactly when it says so.
- Show focus with the one ring, `outline: var(--ring)`. A row inside a menu or
  list draws it inset, `outline-offset: -2px`.
- Keep a container's inset equal on both sides. A quiet control at its start or
  end hangs into the padding by its own inset (`--inset` on a button), so its
  ink lines up with the container's other content.
- Use 16px icons beside words and 14px in small controls. Give an icon-only
  control an accessible name. Words a picture already says to the eye go to
  screen readers in a `.sr-only` span ([`app.css`](../web/src/app.css)), and an
  answer nothing on screen reads out, such as a copy, goes through
  [`announce`](../web/src/lib/ui/foundation/announce.ts).
- Keep what the keyboard opens many times a day, such as the command palette,
  instant. Enter with `--ease-out` and leave in about half the time. Under
  `prefers-reduced-motion`, keep fades and drop movement.
- Keep component styles inside the component: scope a `:global(.x)` rule under
  the component's own element, `.mine :global(.x)`, so it reaches only its own
  children.
- Let the container decide text size: the chat thread sets the reading size and
  a trace sets `--type-md`. Shared components such as
  [`Markdown.svelte`](../web/src/lib/chat/Markdown.svelte) and the parts inherit
  it.
- Give an `<Icon>` its state through `class` or the parent's ARIA attribute, and
  style it from the parent as `.parent :global(.icon)`, since Svelte's scoped
  selectors stop at the component.
- Lift cards with `--raised` and `--rise`, and draw every button and field with
  a part or a scoped rule from the reference.

## Related pages

- [Web client](web.md)
- [Change Albedo](contributing.md)
