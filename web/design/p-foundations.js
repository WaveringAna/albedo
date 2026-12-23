import { icon, codeBlock, live } from './kit.js';
import { $, $$, enhance, toast } from './components.js';
import { theme, applyCurrent, seeds, setSeed, resetPalette } from './state.js';
import { contrast } from '../src/lib/ui/foundation/theme';
import IconGrid from './live/IconGrid.svelte';
import ColourPreview from './live/ColourPreview.svelte';

const roles = [
  [
    'surfaces',
    [
      ['ground', 'the board and the page'],
      ['rail', 'the sidebar, a step off the ground'],
      ['surface', 'windows and panels'],
      ['raised', 'cards, menus, buttons, fields: things that catch light'],
      ['field', 'tracks and fills inside raised things'],
      ['well', 'code and output, sunk into a surface'],
    ],
  ],
  [
    'ink',
    [
      ['text', 'words; 7:1 on every surface'],
      ['muted', 'second-line words, placeholders, times; 4.5:1 everywhere'],
      ['faint', 'icons, disabled things, decoration; 3:1'],
      ['edge', 'the boundary of a control you have to find; 3:1'],
      ['line', 'separators and hairlines; decoration only'],
    ],
  ],
  [
    'accent',
    [
      ['accent', 'fills and indicators; 3:1 against surfaces'],
      ['accent-text', 'words in the accent; 4.5:1'],
      ['accent-soft', 'selected rows and chips'],
      ['on-accent', 'words on an accent fill'],
      ['focus', 'the focus ring; 3:1 against what it sits on'],
    ],
  ],
  [
    'state',
    [
      ['success', 'done, added, passing'],
      ['warning', 'worth a look, not broken'],
      ['danger', 'failed, destructive, removed'],
      ['info', 'neutral news; the accent'],
    ],
  ],
  [
    'who speaks',
    [
      ['agent', 'albedo'],
      ['you', 'the person at the keyboard'],
      ['subagent', 'a child albedo started'],
      ['peer', 'another session writing in'],
    ],
  ],
];
const audit = (t) => [
  ['text', 'text', ['ground', 'rail', 'surface', 'raised', 'field', 'well'], 7],
  [
    'muted',
    'muted',
    ['ground', 'rail', 'surface', 'raised', 'field', 'well'],
    4.5,
  ],
  ['faint', 'faint', ['ground', 'surface', 'field'], 3],
  ['edge', 'edge', ['ground', 'surface'], 3],
  ['accent-text', 'accentText', ['surface', 'accentSoft', 'rail'], 4.5],
  ['on-accent', 'onAccent', ['accent'], 4.5],
  ['focus', 'focus', ['surface', 'field', 'ground'], 3],
  ['danger', 'danger', ['surface', 'dangerSoft'], 4.5],
  ['success', 'success', ['surface', 'successSoft'], 4.5],
  ['warning', 'warning', ['surface', 'warningSoft'], 4.5],
  ['you', 'you', ['surface', 'field'], 4.5],
];
const camel = (s) => s.replace(/-(\w)/g, (_, c) => c.toUpperCase());
const pass = (r, floor) =>
  `<span class="badge" data-tone="${r >= floor ? 'success' : 'danger'}">${r >= floor ? icon('check') : icon('x')}${r.toFixed(1)}</span>`;

function colourPage() {
  const s = seeds();
  return `<header class="doc-head"><h1>colour</h1><p class="lede">three seeds and a contrast make every colour in albedo. the engine walks each role toward its seed until it meets the role's floor, so a theme can be any colours and still be read by anyone.</p></header>
  <div class="theme-lab">
    <div class="card" style="gap:14px">
      <p class="lab-title">your colours, ${theme.mode}</p>
      ${['bg', 'fg', 'accent'].map((k) => `<label class="color-in"><input type="color" data-seed="${k}" value="${s[k]}"><span class="body"><span class="label">${{ bg: 'ground', fg: 'ink', accent: 'accent' }[k]}</span><br><code style="font-size:11px">${s[k]}</code></span></label>`).join('')}
      <div class="field"><label class="label" for="lab-contrast">contrast</label><div class="slider-row"><input id="lab-contrast" class="slider" type="range" min="0" max="100" value="${theme.contrast}"><output></output></div></div>
      <div class="demo-row"><button class="btn" data-size="sm" id="lab-reset">back to haru</button><button class="btn" data-size="sm" data-variant="ghost" id="lab-copy">${icon('copy')}copy as css</button></div>
    </div>
    <div class="stage" data-col style="min-height:0; padding:20px; gap:14px" id="lab-preview">${live('preview')}</div>
  </div>
  <h2>roles</h2>
  <p>parts ask for a role, never a colour. a role says what a colour is for; the engine decides its value for the theme in use.</p>
  <div id="swatches"></div>
  <h2>every floor, measured</h2>
  <p>each pair below is computed live from the theme you are looking at. change the colours above and this table stays green; that is the point of solving rather than picking.</p>
  <div class="table-wrap"><table class="table contrast-table" id="audit"></table></div>
  <h2>in code</h2>
  ${codeBlock(`import { themeVariables } from './lib/ui/foundation/theme'\n\nconst roles = themeVariables({ background: '#f6eff8', foreground: '#584a5c', accent: '#6928bd', contrast: 45 }, 'light')\n// { '--ground': …, '--muted': …, '--edge': …, '--focus': … }; prefs.svelte.ts sets them on <html>`, { file: 'theme.ts', lang: 'js', clip: false })}
  `;
}
function drawColour(el, t) {
  $('#swatches', el).innerHTML = roles
    .map(
      ([g, list]) =>
        `<h3>${g}</h3><div class="swatches">${list.map(([n, use]) => `<div class="swatch"><span class="chip" style="background:var(--${n})"></span><code>--${n}</code><span class="use">${use}</span><span class="use" style="font-family:var(--mono)">${t[camel(n)] || ''}</span></div>`).join('')}</div>`,
    )
    .join('');
  $('#audit', el).innerHTML =
    `<thead><tr><th scope="col">role</th><th scope="col">floor</th><th scope="col">measured against each place it sits</th></tr></thead><tbody>${audit(
      t,
    )
      .map(
        ([n, k, on, floor]) =>
          `<tr><td><span style="display:inline-flex; gap:8px; align-items:center"><span aria-hidden="true" style="width:12px; height:12px; border-radius:3px; background:var(--${n}); box-shadow:inset 0 0 0 1px var(--line)"></span><code>--${n}</code></span></td><td>${floor}:1</td><td><div class="ratio-line" style="display:flex; gap:6px; flex-wrap:wrap">${on.map((b) => `<span style="display:inline-flex; gap:4px; align-items:center; font-size:12px; color:var(--muted)">${b.replace(/[A-Z]/g, (m) => '-' + m.toLowerCase())} ${pass(contrast(t[k], t[b]), floor)}</span>`).join('')}</div></td></tr>`,
      )
      .join('')}</tbody>`;
  window.lucide?.createIcons({ nodes: [el] });
}

const durations = [
  ['--dur-quick', '100ms', 'hover, press, colour: feedback'],
  ['--dur-base', '160ms', 'menus, popovers, tooltips: things that open'],
  ['--dur-slow', '240ms', 'dialogs, sheets: things that take the screen'],
];
const easings = [
  [
    '--ease-out',
    'cubic-bezier(.23, 1, .32, 1)',
    'entering; starts fast so it feels answered',
  ],
  [
    '--ease-in-out',
    'cubic-bezier(.77, 0, .175, 1)',
    'moving across the screen',
  ],
  [
    '--ease-drawer',
    'cubic-bezier(.32, .72, 0, 1)',
    'sheets and drawers, the way phones do it',
  ],
];
const icons = [
  'message-square',
  'message-circle',
  'git-branch',
  'git-fork',
  'terminal',
  'folder',
  'file-code',
  'search',
  'settings',
  'plus',
  'x',
  'check',
  'chevron-right',
  'chevron-down',
  'ellipsis',
  'copy',
  'pin',
  'pencil',
  'archive',
  'trash-2',
  'paperclip',
  'image',
  'arrow-up',
  'square',
  'play',
  'refresh-cw',
  'circle-alert',
  'circle-check',
  'step-check',
  'step-x',
  'info',
  'triangle-alert',
  'clock',
  'calendar',
  'cpu',
  'thought-bubble',
  'sparkles',
  'globe',
  'link',
  'external-link',
  'panel-left',
  'layout-grid',
  'maximize-2',
  'bell',
  'user',
  'users',
  'key-round',
  'plug',
  'webhook',
  'bot',
];

const MAP = [
  ['--bg', '--ground', 'renamed; the board is the ground'],
  ['--rail', '--rail', 'same'],
  ['--surface', '--surface', 'same; windows and panels'],
  ['--title-bar', '--surface', 'headers sit on their window'],
  ['—', '--raised', 'new: cards, menus, buttons and fields catch light'],
  ['--field', '--field', 'now tracks and fills inside raised things'],
  ['--well', '--well', 'same, with --sunk'],
  [
    '--bubble',
    '--tint',
    'one tint for bubbles, questions and cards that wait on you',
  ],
  [
    '--text --muted --faint',
    '--text --muted --faint',
    'same names, now solved to 7, 4.5 and 3:1',
  ],
  ['—', '--edge', 'new: the 3:1 boundary of fields, checkboxes, switches'],
  ['—', '--line', 'new: separators'],
  ['--hover --selected', '--hover --pressed', 'washes over anything'],
  [
    '--accent',
    '--accent + --accent-text',
    'fills stay the seed; words get a solved twin',
  ],
  ['—', '--accent-soft --on-accent', 'selected rows; words on accent fills'],
  [
    '--focus-ring',
    '--focus, drawn with --ring',
    'solid, 3:1 against what it sits on',
  ],
  ['--agent --you --subagent --peer', 'same', 'solved to 4.5:1'],
  [
    '--added',
    '--success',
    'with --warning and --info beside it, each with a -soft',
  ],
  [
    '--shadow --shadow-raised --shadow-lg',
    '--window --float --overlay',
    'plus --rise and --sunk',
  ],
  ['--type-* --weight-*', 'same', 'unchanged'],
  ['border-radius: 23 values', '--r-xs … --r-full', 'six'],
  [
    'lucide paths, strokes 1.3 to 1.75',
    'icons.js',
    "albedo's own drawn set, one stroke from --stroke",
  ],
  ['heights: 17 values', '--h-xs … --h-lg', 'four, one step up on touch'],
  [
    'transitions: 14 durations',
    '--dur-quick --dur-base --dur-slow',
    'three, and three curves',
  ],
];
export default [
  {
    group: 'foundations',
    id: 'colour',
    title: 'colour',
    lede: 'three seeds make every colour role',
    render: colourPage,
    after(el) {
      const redraw = () => drawColour(el, window.__theme || applyCurrent());
      const onTheme = (e) => {
        window.__theme = e.detail;
        // the page element stays when the route changes; its swatches do not
        if ($('#swatches', el)) drawColour(el, e.detail);
        else document.removeEventListener('themechange', onTheme);
      };
      document.addEventListener('themechange', onTheme);
      redraw();
      $$('[data-seed]', el).forEach((inp) =>
        inp.addEventListener('input', () => {
          setSeed(inp.dataset.seed, inp.value);
          inp.closest('label').querySelector('code').textContent = inp.value;
          applyCurrent();
        }),
      );
      const lc = $('#lab-contrast', el);
      lc.addEventListener('input', () => {
        theme.contrast = +lc.value;
        applyCurrent();
        const top = $('#contrast');
        top.value = lc.value;
        top.dispatchEvent(new Event('input'));
      });
      $('#lab-reset', el).addEventListener('click', () => {
        resetPalette();
        applyCurrent();
        location.reload();
      });
      $('#lab-copy', el).addEventListener('click', async () => {
        const t = window.__theme;
        const css =
          ':root {\n' +
          Object.entries(t)
            .map(
              ([k, v]) =>
                `  --${k.replace(/[A-Z]/g, (m) => '-' + m.toLowerCase())}: ${v};`,
            )
            .join('\n') +
          '\n}';
        try {
          await navigator.clipboard.writeText(css);
        } catch {}
        toast({
          title: 'copied the theme',
          desc: `${Object.keys(t).length} roles as css custom properties`,
          tone: 'success',
        });
      });
    },
    live: { preview: ColourPreview },
  },
  {
    group: 'foundations',
    id: 'type',
    title: 'type',
    lede: 'eight sizes, three weights, two scales',
    render: () => `
    <header class="doc-head"><h1>type</h1><p class="lede">the system face of each platform, set in eight sizes and three weights. chrome reads at 13px; conversation reads at 16px. both scale with the text size setting, and nothing sits between the steps.</p></header>
    <div class="stage" data-col data-align="start" style="padding:20px 28px"><div class="specimen" style="width:100%">
      ${[
        ['display', '3xl', 24, 600, 'what albedo found'],
        ['heading', '2xl', 20, 600, 'settings'],
        [
          'reading',
          'xl',
          16,
          400,
          'the tiled board keeps every window mounted.',
        ],
        ['title', 'lg', 14, 500, 'design system'],
        ['body', 'md', 13, 400, 'open a session to start.'],
        ['label', 'sm', 12, 500, 'assistant name'],
        ['caption', 'xs', 11, 400, '2:10 am · 3 tools'],
        ['tiny', '2xs', 10, 600, 'NEW'],
      ]
        .map(
          ([r, k, px, w, s]) =>
            `<div><span class="role">${r}<br><code style="font-size:11px">--type-${k}</code></span><span class="px">${px}/${w}</span><span style="font-size:${px}px; font-weight:${w}">${s}</span></div>`,
        )
        .join('')}
    </div></div>
    <h2>the faces</h2>
    <div class="rules">
      <div class="rule"><h3>${icon('type')}--sans</h3><ul><li>the platform's own face: SF on apple, Segoe on windows</li><li>tracking tightens only at 20px and up, to −0.01em</li><li>numbers that line up use <code>tabular-nums</code></li></ul></div>
      <div class="rule"><h3>${icon('code')}--mono</h3><ul><li>code, paths, ids, commands and measurements</li><li>never as a costume for looking technical</li><li>one step smaller than the text around it</li></ul></div>
      <div class="rule"><h3><span class="face">(・ω・)</span>--face</h3><ul><li>a rounded japanese face for kaomoji, so albedo's face reads soft</li><li>only for the face; never for words</li></ul></div>
      <div class="rule"><h3>${icon('text')}weights</h3><ul><li>400 for reading, 500 for controls and labels, 600 for headings and names</li><li>bold in prose is 600, not the browser's 700</li><li>each size and weight is a font instance the browser keeps, so there are only these</li></ul></div>
    </div>
    <h2>in code</h2>${codeBlock(`.label { font-size: calc(var(--type-sm) * var(--ui-scale)); font-weight: var(--weight-medium); }\n.message .prose { font-size: calc(var(--type-xl) * var(--canvas-scale)); }`, { file: 'type.css', lang: 'css', clip: false })}`,
  },
  {
    group: 'foundations',
    id: 'space-and-size',
    title: 'space and size',
    lede: 'a 4px rhythm and four control heights',
    render: () => `
    <header class="doc-head"><h1>space and size</h1><p class="lede">space comes in nine steps on a 4px rhythm, with two half steps for dense rows. controls come in four heights; on a touch screen each one takes the next step up, so nothing is smaller than a fingertip.</p></header>
    <h2>space</h2><div class="stage" data-col data-align="start"><div class="ladder">${[
      [1, 2],
      [2, 4],
      [3, 6],
      [4, 8],
      [5, 12],
      [6, 16],
      [7, 24],
      [8, 32],
      [9, 48],
    ]
      .map(
        ([n, px]) =>
          `<div><code>--space-${n}</code><span>${px}px</span><i class="bar" style="width:${px * 4}px"></i></div>`,
      )
      .join('')}</div></div>
    <p>tight inside a group, generous between groups, and more above a heading than below it. a row's padding is 6 and 8; a card's is 16; a dialog's is 24.</p>
    <h2>control heights</h2>
    <div class="stage" style="align-items:flex-end">${[
      ['xs', 20, 'kbd, badge'],
      ['sm', 24, 'toolbar buttons, chips'],
      ['md', 32, 'buttons, fields, rows'],
      ['lg', 40, 'the main action in a dialog'],
    ]
      .map(
        ([k, px, use]) =>
          `<div class="tile"><button class="btn" style="--h:${px}px; ${k === 'xs' ? 'font-size:11px; --px:6px' : ''}">${k}</button><code>--h-${k}</code><span>${px}px · ${use}</span></div>`,
      )
      .join('')}</div>
    <h3>which height where</h3>
    <div class="rules"><div class="rule"><h3>${icon('rows-3')}md, 32</h3><ul><li>forms and panes: fields, selects, the buttons that act on them</li><li>a segmented track is a 32 control; its segments sit inside it at 28</li></ul></div><div class="rule"><h3>${icon('panel-top')}sm, 24</h3><ul><li>toolbars and the composer: icon buttons, the model chip, copy and wrap</li><li>never the only way to do something important</li></ul></div></div>
    <div class="alert" style="margin-top:16px">${icon('hand')}<div class="title">touch takes the next step</div><div class="body">under <code>pointer: coarse</code>, sm becomes 32, md 40 and lg 44. a pointer target is never under 24 by 24, the WCAG 2.2 minimum.</div></div>`,
  },
  {
    group: 'foundations',
    id: 'radius-and-elevation',
    title: 'radius and elevation',
    lede: 'six corners and how much light a surface gives back',
    render: () => `
    <header class="doc-head"><h1>radius and elevation</h1><p class="lede">corners come in six sizes, and an inner corner is its outer corner less the padding between them. depth comes from light: raised things are lighter and rest on a soft contact shadow; sunk things are darker and sit under the surface that holds them. in the dark, where shadows vanish, floating things add a faint light edge instead.</p></header>
    <h2>radius</h2>
    <div class="stage">${[
      ['xs', 4, 'kbd, checkbox'],
      ['sm', 6, 'small buttons, chips'],
      ['md', 8, 'buttons, fields, rows'],
      ['lg', 12, 'cards, menus'],
      ['xl', 16, 'windows, dialogs'],
      ['full', 999, 'badges, avatars, switches'],
    ]
      .map(
        ([k, px, use]) =>
          `<div class="tile"><div style="border-radius:${Math.min(px, 36)}px"></div><code>--r-${k}</code><span>${use}</span></div>`,
      )
      .join('')}</div>
    <h3>nested corners</h3>
    <div class="stage"><div class="pane" style="position:static; width:220px" role="presentation"><div class="item" style="background:var(--hover)">${icon('pin')}<span class="body"><span class="title">a row in a menu</span></span></div><div class="item">${icon('pencil')}<span class="body"><span class="title">12 = 8 + 4</span></span></div></div><p style="max-width:32ch; color:var(--muted); margin:0">a menu is <code>--r-lg</code> 12 with 4 of padding, so its rows are <code>--r-md</code> 8. the curves stay parallel.</p></div>
    <h2>elevation</h2>
    <div class="stage"><div class="elev">
      <div style="background:var(--ground); box-shadow:inset 0 0 0 1px var(--line)">ground</div>
      <div style="background:var(--rail)">rail</div>
      <div style="background:var(--surface); box-shadow:var(--window)">surface · window</div>
      <div style="background:var(--raised); box-shadow:var(--rise)">raised · rise</div>
      <div style="background:var(--raised); box-shadow:var(--float)">float · menus</div>
      <div style="background:var(--raised); box-shadow:var(--overlay)">overlay · dialogs</div>
      <div style="background:var(--well); box-shadow:var(--sunk)">well · sunk</div>
      <div style="background:var(--field); box-shadow:var(--sunk)">field · tracks</div>
    </div></div>
    <h2>the rules</h2><div class="rules"><div class="rule" data-kind="do"><h3>${icon('check')}do</h3><ul><li>declare depth once: a shadow, or a tint, not a border under a shadow</li><li>stop at two boxes deep: a card in a window, never a card in a card in a window</li></ul></div><div class="rule" data-kind="dont"><h3>${icon('x')}don't</h3><ul><li>draw a coloured stripe down one side of a card or alert</li><li>use a hard offset shadow, or glass as decoration</li></ul></div></div>`,
  },
  {
    group: 'foundations',
    id: 'motion',
    title: 'motion',
    lede: 'three durations, three curves, one reason each',
    render: () => `
    <header class="doc-head"><h1>motion</h1><p class="lede">motion says where something came from and that albedo heard you. it is quick, it starts fast, it leaves faster than it arrived, and anything you summon from the keyboard, many times a day, simply appears.</p></header>
    <div class="stage" data-col><div class="curve-demo" id="curves">${easings.map(([k, v, use]) => `<div class="row"><span><code>${k}</code><br><span style="color:var(--muted); font-size:12px">${use}</span></span><div class="track"><span class="dot" data-ease="${v}"></span></div></div>`).join('')}</div><button class="btn" id="play" style="align-self:center">${icon('play')}play</button></div>
    <h2>durations</h2><div class="table-wrap"><table class="table"><thead><tr><th scope="col">token</th><th scope="col">value</th><th scope="col">for</th></tr></thead><tbody>${durations.map(([k, v, f]) => `<tr><td><code>${k}</code></td><td>${v}</td><td>${f}</td></tr>`).join('')}</tbody></table></div>
    <h2>the rules</h2>
    <div class="rules">
      <div class="rule" data-kind="do"><h3>${icon('check')}do</h3><ul><li>grow menus and popovers from their trigger (<code>--origin</code>); dialogs grow from the centre</li><li>press with <code>scale(.97)</code> on pointer-down, so the button answers before the click lands</li><li>enter with ease-out; leave in about half the time</li><li>use transitions for things that can be interrupted, like toasts piling up</li></ul></div>
      <div class="rule" data-kind="dont"><h3>${icon('x')}don't</h3><ul><li>animate the command palette, a menu opened by arrow key, or anything bound to a shortcut</li><li>start from <code>scale(0)</code>; nothing arrives from nowhere</li><li>fade sections in as you scroll, or move anything because the page scrolled</li><li>animate width, height or margins in a hot path</li></ul></div>
    </div>
    <div class="alert" style="margin-top:16px">${icon('accessibility')}<div class="title">reduced motion keeps the meaning</div><div class="body">with <code>prefers-reduced-motion</code>, slides, scales and springs go; fades and colour changes stay. spinners slow down rather than stop, and albedo's face holds its first frame.</div></div>`,
    after(el) {
      $('#play', el).addEventListener('click', () =>
        $$('.dot', el).forEach((d) => {
          const w = d.parentElement.offsetWidth - 28;
          d.animate(
            [
              { transform: 'translateX(0)' },
              { transform: `translateX(${w}px)` },
            ],
            {
              duration: 900,
              easing: d.dataset.ease,
              fill: 'forwards',
              direction: d._out ? 'reverse' : 'normal',
            },
          );
          d._out = !d._out;
        }),
      );
    },
  },
  {
    group: 'foundations',
    id: 'states-and-focus',
    title: 'states and focus',
    lede: 'what every part does when you touch it',
    render: () => `
    <header class="doc-head"><h1>states and focus</h1><p class="lede">every interactive part has the same set of states, drawn the same way. the state comes from an aria attribute, so a part cannot look selected, pressed or invalid without telling assistive technology too.</p></header>
    <div class="stage" data-align="start"><div class="states">
      <div><span class="demo-label">rest</span><button class="btn">rename</button></div>
      <div><span class="demo-label">hover · a 4% ink wash</span><button class="btn" style="background:color-mix(in oklab, var(--raised), var(--text) 4%)">rename</button></div>
      <div><span class="demo-label">pressed · scale .97</span><button class="btn" style="transform:scale(.97)">rename</button></div>
      <div><span class="demo-label">focus · the ring</span><button class="btn" style="outline:var(--ring); outline-offset:var(--ring-offset)">rename</button></div>
      <div><span class="demo-label">aria-pressed · on</span><button class="btn" aria-pressed="true">${icon('pin')}pinned</button></div>
      <div><span class="demo-label">aria-busy</span><button class="btn" aria-busy="true"><span class="spinner"></span><span>saving</span></button></div>
      <div><span class="demo-label">disabled · half ink</span><button class="btn" disabled>rename</button></div>
      <div><span class="demo-label">aria-invalid</span><input class="input" aria-invalid="true" value="htp://" aria-label="url" style="width:140px"></div>
      <div><span class="demo-label">aria-selected</span><div role="listbox" aria-label="example"><div class="item" role="option" aria-selected="true" style="width:150px">${icon('message-square')}<span class="body"><span class="title">design system</span></span></div></div></div>
      <div><span class="demo-label">aria-current</span><nav class="breadcrumb" aria-label="example"><ol><li><a href="#/start/home">alpha</a></li><li><span aria-current="page">chat</span></li></ol></nav></div>
    </div></div>
    <h2>the ring</h2>
    <p>one ring for everything: 2px of <code>--focus</code>, 2px away from the part, shown only for keyboard focus. <code>--focus</code> is solved to 3:1 against the ground, the surface and a field, so it shows on all of them. fields keep it 1px close, and rows inside menus draw it inside their own corners.</p>
    <div class="stage"><button class="btn" style="outline:var(--ring); outline-offset:2px">a button</button><input class="input" style="width:160px; box-shadow:none; outline:var(--ring); outline-offset:1px" value="a field" aria-label="example field"><div class="pane" style="position:static" role="presentation"><div class="item" style="background:var(--hover); outline:2px solid var(--focus); outline-offset:-2px">${icon('pencil')}<span class="body"><span class="title">a row</span></span></div></div></div>`,
  },
  {
    group: 'foundations',
    id: 'icons',
    title: 'icons',
    lede: "albedo's own, drawn by hand",
    render: () => `
    <header class="doc-head"><h1>icons</h1><p class="lede">albedo's own set, drawn by hand on a 24 grid: soft corners, a little wobble, a curl where it earns one, and still clear at 16px. they take the stroke from <code>--stroke</code> and the colour from the text around them. an icon goes beside a word or carries an aria-label; it never carries meaning the words leave out.</p></header>
    <div class="stage">${live('grid')}</div>
    <h2>the rules</h2><div class="rules"><div class="rule" data-kind="do"><h3>${icon('check')}do</h3><ul><li>use 14px inside small controls and badges, 20px only in empty states</li><li>colour an icon <code>--muted</code> beside text, and the state colour when it is the state</li></ul></div><div class="rule" data-kind="dont"><h3>${icon('x')}don't</h3><ul><li>mix in icons from another set; draw the missing one in this hand (the style guide is in icons/notes.md)</li><li>use an emoji where an icon belongs; kaomoji are albedo's face, not icons</li></ul></div></div>`,
    live: { grid: [IconGrid, { names: icons }] },
  },
  {
    group: 'foundations',
    id: 'words',
    title: 'words',
    lede: 'how albedo talks in its own interface',
    render: () => `
    <header class="doc-head"><h1>words</h1><p class="lede">the interface talks the way albedo does: lowercase, plain, specific. a control says what it does; an error says what went wrong and what to do now.</p></header>
    <div class="words">${[
      ['buttons are a verb and its object', 'archive session', 'ok'],
      [
        'errors name the problem and the way out',
        'start the address with https://',
        'invalid input',
      ],
      [
        'empty places say what goes there',
        'open a session to start. windows can sit anywhere.',
        'nothing here',
      ],
      [
        'labels are lowercase; names keep their own spelling',
        'sign in to GitHub',
        'Sign In To Github',
      ],
      [
        'confirm only what cannot be undone',
        'delete 3 worktrees? their files go too.',
        'are you sure?',
      ],
      [
        "the face is albedo's alone",
        '(・ω・) albedo is thinking',
        '🤖 Processing...',
      ],
    ]
      .map(
        ([rule, yes, no]) =>
          `<div class="card"><p style="font-weight:500">${rule}</p><p class="say">${icon('check')} ${yes}</p><p class="not">${no}</p></div>`,
      )
      .join('')}</div>`,
  },
  {
    group: 'foundations',
    id: 'from-the-app',
    title: 'from the app today',
    lede: 'how the web client moved onto the system',
    render: () => `
    <header class="doc-head"><h1>from the app today</h1><p class="lede">the system kept the web client's names where it could and its three-seed theming whole. this is what each token became, and the order the parts moved in without a flag day.</p></header>
    <div class="table-wrap"><table class="table"><caption>web/src/app.css before the move, and the role that replaced it</caption><thead><tr><th scope="col">before</th><th scope="col">in the system</th><th scope="col">note</th></tr></thead><tbody>${MAP.map(([a, b, n]) => `<tr><td><code>${a}</code></td><td><code>${b}</code></td><td style="color:var(--muted)">${n}</td></tr>`).join('')}</tbody></table></div>
    <h2>the order it moved in</h2>
    <ol class="a11y-list" style="list-style:decimal; padding-inline-start:1.2em">
      <li style="display:list-item">run <code>deriveTheme()</code> in <code>prefs.svelte.ts</code> where the seeds are set today; write its roles on <code>&lt;html&gt;</code>. the color-mix derivations in app.css go, and every existing theme gets its floors.</li>
      <li style="display:list-item">add the scales (space, radius, heights, motion) and the old names as aliases of the new ones, so nothing breaks on the day.</li>
      <li style="display:list-item">build four primitives as svelte components first: <b>button</b>, <b>field</b>, <b>item</b> and <b>pane</b>. menus, pickers, the rail and search are made of them.</li>
      <li style="display:list-item">move <code>Menu.svelte</code> onto pane and item, then the composer, trace and tool step onto their parts here.</li>
      <li style="display:list-item">still to do: delete each alias when nothing reads it; <code>files.find</code> says when.</li>
    </ol>`,
  },
];
