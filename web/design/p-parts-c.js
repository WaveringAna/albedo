import { icon as i, live } from './kit.js';
import { $, $$, toast } from './components.js';
import BadgeDemo from './live/BadgeDemo.svelte';
import BadgeDemoSource from './live/BadgeDemo.svelte?raw';
import BarListDemo from './live/BarListDemo.svelte';
import BarListDemoSource from './live/BarListDemo.svelte?raw';
import CalendarHeatmapDemo from './live/CalendarHeatmapDemo.svelte';
import CalendarHeatmapDemoSource from './live/CalendarHeatmapDemo.svelte?raw';
import ConfettiDemo from './live/ConfettiDemo.svelte';
import ConfettiDemoSource from './live/ConfettiDemo.svelte?raw';
import CountUpDemo from './live/CountUpDemo.svelte';
import CountUpDemoSource from './live/CountUpDemo.svelte?raw';
import LoadingDemo from './live/LoadingDemo.svelte';
import LoadingDemoSource from './live/LoadingDemo.svelte?raw';
import ProgressBarDemo from './live/ProgressBarDemo.svelte';
import ProgressBarDemoSource from './live/ProgressBarDemo.svelte?raw';
import PunchcardDemo from './live/PunchcardDemo.svelte';
import PunchcardDemoSource from './live/PunchcardDemo.svelte?raw';
import StatTileDemo from './live/StatTileDemo.svelte';
import StatTileDemoSource from './live/StatTileDemo.svelte?raw';
import SeparatorDemo from './live/SeparatorDemo.svelte';
import SeparatorDemoSource from './live/SeparatorDemo.svelte?raw';
import ShareCardDemo from './live/ShareCardDemo.svelte';
import ShareCardDemoSource from './live/ShareCardDemo.svelte?raw';
import StoryDemo from './live/StoryDemo.svelte';
import StoryDemoSource from './live/StoryDemo.svelte?raw';

const C = 'content',
  S = 'status',
  ST = 'stats';
const days = [
  ['mon', 182, 41],
  ['tue', 240, 66],
  ['wed', 131, 28],
  ['thu', 305, 92],
  ['fri', 268, 71],
  ['sat', 64, 12],
  ['sun', 118, 33],
];
function chartSVG() {
  const W = 560,
    H = 200,
    pad = 28,
    max = 320,
    bw = 26,
    gap = (W - pad - days.length * bw * 2) / days.length;
  let s = `<svg viewBox="0 0 ${W} ${H + 24}" role="img" aria-labelledby="ch-t ch-d"><title id="ch-t">tokens per day, this week</title><desc id="ch-d">input and output tokens in thousands; thursday was the busiest at 305k in and 92k out.</desc><g class="grid">`;
  for (const v of [0, 100, 200, 300]) {
    const y = H - (v / max) * H;
    s += `<line x1="${pad}" x2="${W}" y1="${y}" y2="${y}"/>`;
  }
  s += '</g><g class="axis">';
  for (const v of [0, 100, 200, 300]) {
    const y = H - (v / max) * H;
    s += `<text x="0" y="${y + 4}">${v}k</text>`;
  }
  days.forEach(([d], n) => {
    s += `<text x="${pad + n * (bw * 2 + gap) + bw}" y="${H + 18}" text-anchor="middle">${d}</text>`;
  });
  s += '</g>';
  days.forEach(([d, a, b], n) => {
    const x = pad + n * (bw * 2 + gap);
    const ha = (a / max) * H,
      hb = (b / max) * H;
    s += `<rect class="bar" role="img" tabindex="0" rx="4" x="${x}" y="${H - ha}" width="${bw - 2}" height="${ha}" data-label="${d}, input" data-value="${a}k tokens" aria-label="${d}: ${a}k input tokens"/>`;
    s += `<rect class="bar" role="img" data-series="2" tabindex="0" rx="4" x="${x + bw}" y="${H - hb}" width="${bw - 2}" height="${hb}" data-label="${d}, output" data-value="${b}k tokens" aria-label="${d}: ${b}k output tokens"/>`;
  });
  return s + '</svg>';
}
const rows = [
  ['design system', 'albedo', 'opus 5', '1.2m', 'today'],
  ['bonsai cache tuning', 'llama-cpp-bonsai', 'gpt-5.6-luna', '640k', 'today'],
  ['mcp editor parity', 'albedo', 'opus 5', '2.9m', 'yesterday'],
  ['ghostty light mode', 'fleet', 'sonnet 5', '88k', 'oct 10'],
  ['valefar rebuild', 'fleet', 'sonnet 5', '310k', 'oct 8'],
  ['landing page orbits', 'albedo', 'opus 5', '1.6m', 'oct 23'],
];
const sortKey = {
  today: 4,
  yesterday: 3,
  'oct 23': 2,
  'oct 10': 1,
  'oct 8': 0,
};

export default [
  {
    group: C,
    id: 'card',
    title: 'card',
    lede: 'a raised, lit block that holds one thing: a session, a choice, a result. a pressable card lifts a pixel.',
    demo: `
<article class="card" style="width:280px">
  <header><span class="avatar" data-kind="face">・ω・</span><div><h3>design system</h3><p>~/Developer/albedo · 14 turns</p></div></header>
  <p style="margin:0; color:var(--muted)">seventy-five parts on one set of tokens.</p>
  <footer><button class="btn" data-size="sm" data-variant="ghost">archive</button><button class="btn" data-size="sm">open</button></footer>
</article>
<a class="card" href="#/flows/a-turn" style="width:240px"><header><div><h3>watch a turn</h3><p>the parts working together</p></div><span style="margin-inline-start:auto; color:var(--muted)">${i('arrow-right')}</span></header></a>
<div class="card" data-tone="accent" style="width:220px"><b>waiting on you</b><span style="color:var(--muted)">albedo asked which surface to use.</span></div>`,
    do: ['hold one thing you might act on'],
    dont: [
      'nest a card in a card',
      'make a grid of identical icon-and-heading cards the page',
    ],
    a11y: [
      'a pressable card is a single link or button; everything inside is its name',
    ],
    tokens: ['--raised', '--rise', '--float', '--r-lg'],
  },
  {
    group: C,
    id: 'item',
    title: 'item',
    lede: 'the one row. menus, the rail, pickers, search results and lists are all made of it.',
    demo: `
<div class="on-surface" style="width:min(380px,100%); padding:6px; display:grid; gap:1px" role="list">
  <div class="item" role="listitem">${i('message-square')}<span class="body"><span class="title">design system</span><span class="desc">~/Developer/albedo</span></span><span class="meta">now</span></div>
  <div class="item" role="listitem"><span class="avatar" data-size="sm" data-kind="subagent">sc</span><span class="body"><span class="title">scout</span><span class="desc">a child, reading the skills</span></span><span class="badge" data-tone="accent">working</span></div>
  <div class="item" role="listitem">${i('plug')}<span class="body"><span class="title">notion</span><span class="desc">66 tools</span></span><button class="btn" data-size="sm">sign in</button></div>
  <div class="item" role="listitem" aria-current="true">${i('terminal')}<span class="body"><span class="title">valefar rebuild</span></span><kbd>⌘2</kbd></div>
</div>`,
    do: ['lead with what it is, end with what to do or how it stands'],
    dont: ['make two kinds of row that look almost alike'],
    a11y: [
      'its role comes from where it is: <code>menuitem</code>, <code>option</code>, <code>listitem</code>, or a link',
      'selected and current are aria attributes, drawn the same everywhere',
    ],
    tokens: ['--hover', '--accent-soft', '--h-md', '--r-md'],
  },
  {
    group: C,
    id: 'badge',
    title: 'badge',
    lede: 'a small fact about something: a count, a state, a tag. never a button.',
    demo: live('demo'),
    do: ['say the state in words; colour only repeats it'],
    dont: ['make one pressable'],
    a11y: [
      'a dot alone has an aria-label',
      'tone text is solved to 4.5:1 on its own tint',
    ],
    tokens: ['--field', '--success-soft', '--danger-soft', '--r-full'],
    live: { demo: BadgeDemo },
    code: [['BadgeDemo.svelte', BadgeDemoSource]],
  },

  {
    group: C,
    id: 'avatar',
    title: 'avatar',
    lede: 'who: a person by initials or picture, albedo by its face, a subagent or peer in its speaker colour.',
    demo: `
<span class="avatar" data-size="lg">an</span><span class="avatar" data-size="lg" data-kind="face">・ω・</span><span class="avatar" data-kind="you">dw</span><span class="avatar" data-kind="subagent">sc</span><span class="avatar" data-kind="peer">pr</span>
<span class="avatar-stack"><span class="avatar" data-size="sm" data-kind="subagent">a</span><span class="avatar" data-size="sm" data-kind="peer">b</span><span class="avatar" data-size="sm">+3</span></span>`,
    do: ['use the speaker colours so a mail bubble and its avatar match'],
    dont: ['use a picture for albedo; it has a face'],
    a11y: [
      'decorative beside a name; given a name with <code>aria-label</code> when alone',
    ],
    tokens: ['--accent-soft', '--you', '--subagent', '--peer'],
  },
  {
    group: C,
    id: 'alert',
    title: 'alert',
    lede: 'something to know about the place you are in, said where it applies.',
    demo: `
<div style="display:grid; gap:10px; width:min(520px,100%)">
  <div class="alert" role="status">${i('info')}<div class="title">this session is on another daemon</div><div class="body">it runs on valefar; files you attach upload there.</div></div>
  <div class="alert" data-tone="warning" role="status">${i('triangle-alert')}<div class="title">context is 91% full</div><div class="body">albedo will compact at the next turn.</div><div class="actions"><button class="btn" data-size="sm">compact now</button></div></div>
  <div class="alert" data-tone="danger" role="alert">${i('circle-alert')}<div class="title">signed out of claude</div><div class="body">turns will fail until you sign in again.</div><div class="actions"><button class="btn" data-size="sm" data-variant="primary">sign in</button></div></div>
  <div class="alert" data-tone="success" role="status">${i('circle-check')}<div class="title">the gate passed</div><div class="body">all 412 checks, in 3m 10s.</div></div>
</div>`,
    do: ['say what it means and what to do'],
    dont: [
      'put a thick coloured stripe down its side',
      'use it for news that does not stay true; that is a toast',
    ],
    a11y: [
      '<code>role="status"</code>, or <code>role="alert"</code> when it stops work',
      'each tone has its own icon, so colour is never the only cue',
    ],
    tokens: [
      '--info-soft',
      '--warning-soft',
      '--danger-soft',
      '--success-soft',
      '--r-lg',
    ],
  },
  {
    group: C,
    id: 'empty',
    title: 'empty',
    lede: "a place with nothing in it yet: albedo's face, what is empty, and the ways to start.",
    demo: `
<div class="on-surface" style="width:min(460px,100%)"><div class="empty">
  <span class="face" aria-hidden="true">(・ω・)ﾉ</span><h3>an empty board</h3>
  <div class="actions"><button class="btn">open a session <kbd>⌘K</kbd></button><button class="btn" data-variant="primary">new session <kbd>S</kbd></button></div>
</div></div>`,
    do: ['name what is empty and offer the ways to start'],
    dont: ['explain the place in a paragraph'],
    a11y: ['the face is decorative; the heading says what is empty'],
    tokens: ['--accent-text', '--muted'],
  },
  {
    group: C,
    id: 'separator',
    title: 'separator',
    lede: 'a hairline between groups that space alone cannot separate.',
    demo: `
<div style="width:min(360px,100%); display:grid; gap:14px"><span>above</span><hr class="sep"><span>below</span><div class="sep-label" role="separator" aria-label="yesterday">yesterday</div>
<div style="display:flex; gap:12px; align-items:center; height:24px"><span>left</span><span class="sep" role="separator" aria-orientation="vertical"></span><span>right</span></div></div>
${live('demo')}`,
    do: [
      'try more space first',
      'use the wavy one once in a list, for a place the reader looks for: what is new in a chat',
    ],
    dont: ['box every group'],
    a11y: [
      'an <code>hr</code>, or <code>role="separator"</code> when it carries a label',
      'the wave is decoration; the label says what follows',
    ],
    tokens: ['--line', '--accent'],
    live: { demo: SeparatorDemo },
    code: [['SeparatorDemo.svelte', SeparatorDemoSource]],
  },
  {
    group: C,
    id: 'accordion',
    title: 'accordion',
    lede: 'sections that fold, one open at a time: categories of settings.',
    demo: `
<div class="accordion" style="width:min(520px,100%)">
  <details name="acc" open><summary>appearance <span class="note">theme, colours, text</span>${i('chevron-right').replace('<i ', '<i class="chev" ')}</summary><div class="content">three colours and a contrast make the theme; text size scales chrome and chat together.</div></details>
  <details name="acc"><summary>sidebar <span class="note">side, rows, filters</span>${i('chevron-right').replace('<i ', '<i class="chev" ')}</summary><div class="content">left or right, and which sessions show.</div></details>
  <details name="acc"><summary>chat windows <span class="note">traces, follow, faces</span>${i('chevron-right').replace('<i ', '<i class="chev" ')}</summary><div class="content">collapse traces, follow the end, animate faces.</div></details>
</div>`,
    do: ['let people scan the headings'],
    dont: ['hide the one thing everyone needs'],
    keys: [['Enter or Space', 'opens or closes a section']],
    a11y: [
      'native <code>details</code> with a shared <code>name</code>, so only one opens; nothing to wire',
    ],
    tokens: ['--line', '--muted', '--dur-slow'],
  },
  {
    group: C,
    id: 'collapsible',
    title: 'collapsible',
    lede: 'one fold for what most people skip: the rest of a long output, an advanced option.',
    demo: `
<div class="collapsible" style="width:min(460px,100%)"><details><summary>${i('chevron-right').replace('<i ', '<i class="chev" ')}show 38 more lines</summary><pre style="margin:8px 0 0; font:12px/1.6 var(--mono); color:var(--muted)">ok  test/session  2.1s\nok  test/runtime  4.8s\nok  test/kernel   9.3s</pre></details></div>`,
    do: ['say what is folded and how much'],
    dont: ['fold the answer'],
    keys: [['Enter or Space', 'toggles']],
    a11y: ['a native <code>details</code>'],
    tokens: ['--muted', '--hover'],
  },
  {
    group: C,
    id: 'table',
    title: 'table',
    lede: 'rows and columns of facts. numbers line up on the right.',
    demo: `
<div class="table-wrap" style="width:min(560px,100%)"><table class="table"><caption>token use by model, this week</caption>
<thead><tr><th scope="col">model</th><th scope="col">turns</th><th scope="col" data-num>tokens</th><th scope="col" data-num>cache hits</th></tr></thead>
<tbody><tr><td>opus 5</td><td>212</td><td data-num>5.7m</td><td data-num>81%</td></tr><tr><td>sonnet 5</td><td>96</td><td data-num>1.1m</td><td data-num>74%</td></tr><tr><td>gpt-5.6-luna</td><td>58</td><td data-num>940k</td><td data-num>66%</td></tr></tbody></table></div>`,
    do: ['caption it', 'right-align numbers and use tabular figures'],
    dont: ['use it for layout'],
    a11y: ['real <code>th scope</code> headers and a caption'],
    tokens: ['--well', '--line', '--muted'],
  },
  {
    group: C,
    id: 'data-table',
    title: 'data table',
    lede: 'a table you work in: filter it, sort it, select rows and act on them together.',
    demo: `
<div data-table style="width:100%">
  <div class="dt-bar"><label class="input-group" style="width:240px">${i('search')}<input data-filter placeholder="filter sessions" aria-label="filter sessions"></label>
  <div class="demo-row" data-bulk hidden><button class="btn" data-size="sm">${i('pin')}pin</button><button class="btn" data-size="sm" data-variant="danger">${i('archive')}archive</button></div></div>
  <div class="table-wrap" tabindex="0" role="region" aria-label="sessions"><table class="table"><thead><tr><th scope="col"><input type="checkbox" class="check" aria-label="select all"></th><th scope="col" aria-sort="descending"><button class="sort">session ${i('arrow-up')}</button></th><th scope="col" data-priority="low"><button class="sort">workspace ${i('arrow-up')}</button></th><th scope="col" data-priority="low">model</th><th scope="col" data-num><button class="sort">tokens ${i('arrow-up')}</button></th><th scope="col" data-priority="mid"><button class="sort">last turn ${i('arrow-up')}</button></th><th scope="col"><span class="sr-only">actions</span></th></tr></thead>
  <tbody>${rows.map(([n, w, m, t, d]) => `<tr><td><input type="checkbox" class="check" aria-label="select ${n}"></td><td data-wrap>${n}</td><td data-priority="low" style="color:var(--muted)">${w}</td><td data-priority="low">${m}</td><td data-num data-sort="${parseFloat(t) * (t.endsWith('m') ? 1000 : 1)}">${t}</td><td data-priority="mid" data-sort="${sortKey[d]}" style="color:var(--muted)">${d}</td><td class="row-actions"><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="more for ${n}">${i('ellipsis')}</button></td></tr>`).join('')}</tbody></table></div>
  <div class="dt-foot"><span data-count></span><span class="sr-only" aria-live="polite" data-live></span></div>
</div>`,
    do: [
      'show bulk actions only once something is selected',
      'say the sort in the header and to screen readers',
      'give each column a priority, so a narrow window drops the least needed first and the row menu still reaches them',
    ],
    dont: ['make the whole row a link and hold checkboxes too'],
    keys: [
      ['Space', 'on a row checkbox, selects it'],
      ['Enter', 'on a header, sorts by it'],
    ],
    a11y: [
      'sorted columns carry <code>aria-sort</code>; changes are announced politely',
      'select-all goes mixed when some rows are chosen',
    ],
    tokens: ['--well', '--hover', '--accent'],
    source: false,
  },
  {
    group: C,
    id: 'typography',
    title: 'typography',
    lede: 'prose: what albedo writes in a turn and people write in notes, set to read.',
    demo: `
<article class="prose" style="max-width:62ch">
  <h2 style="margin-top:0">what i found</h2>
  <p>the <strong>tiled board</strong> keeps every window mounted, and a move only changes <em>where</em> it shows. a <code>section</code> is a tile with a name; see <a href="#/content/card">cards</a> for the rest.</p>
  <ul><li>splits hold any tile: a window, tabs, a canvas</li><li>notes tie to a passage and follow it</li></ul>
  <blockquote>a quote, to see how block quotes sit next to lists</blockquote>
  <ol><li>first</li><li>second, with <mark>a highlight</mark></li></ol>
  <p class="meta">that's the short version (・ω・)</p>
</article>`,
    do: ['keep lines near 70 characters'],
    dont: ['set prose in the chrome size'],
    a11y: [
      'links are underlined as well as coloured',
      'headings step down one level at a time',
    ],
    tokens: ['--type-xl', '--canvas-scale', '--accent-text', '--field'],
  },
  {
    group: C,
    id: 'chart',
    title: 'chart',
    lede: 'a few numbers over time: usage by day. bars you can point at or tab to, and a sentence that says the same.',
    demo: `
<div class="chart" data-bars style="width:min(600px,100%)">
  <div class="legend"><span><i></i>input</span><span><i data-series="2"></i>output</span></div>
  ${chartSVG()}
  <p class="readout" aria-live="polite">this week: 1.3m in, 343k out</p>
</div>`,
    do: ['say the takeaway in words beside it', 'start bars at zero'],
    dont: ['tell series apart by colour alone; label them'],
    a11y: [
      'the svg is an image with a title and a description; every bar is focusable and named',
      'the readout repeats what you point at, politely',
    ],
    tokens: ['--accent', '--line', '--muted'],
    source: false,
  },
  {
    group: C,
    id: 'carousel',
    title: 'carousel',
    lede: 'pictures in a row you can swipe: screenshots albedo took, images someone shared.',
    demo: `
<div class="carousel" role="region" aria-roledescription="carousel" aria-label="screenshots" style="width:min(640px,100%); --per:1.3">
  <div class="track" tabindex="0" aria-label="screenshots, use arrow keys">
    ${['real-tiles', 'sketch-lit-light', 'sketch-lit-dark', 'sketch-hairline', 'real-tools'].map((n) => `<div class="slide"><div class="ratio" style="--ratio:16/10"><img src="img/${n}.jpg" alt="${n.replace('-', ' ')}" loading="lazy"></div></div>`).join('')}
  </div>
  <div class="controls"><button class="btn" data-icon data-size="sm" data-prev aria-label="previous picture">${i('chevron-left')}</button><div class="dots"></div><button class="btn" data-icon data-size="sm" data-next aria-label="next picture">${i('chevron-right')}</button></div>
</div>`,
    do: ['show the next picture peeking in'],
    dont: ['advance by itself'],
    keys: [
      ['← →', 'on the track, the next or previous picture'],
      ['Tab', 'to the buttons and dots'],
    ],
    a11y: [
      'a labelled region; each slide says “n of 5”',
      'it never moves unless you move it',
    ],
    tokens: ['--r-lg', '--edge', '--accent'],
  },
  {
    group: C,
    id: 'aspect-ratio',
    title: 'aspect ratio',
    lede: 'a frame that keeps its shape while its picture loads: images, video, artifact previews.',
    demo: `
<div style="display:flex; gap:16px; flex-wrap:wrap; width:100%"><div class="ratio" style="--ratio:16/9; width:280px"><img src="img/real-tiles.jpg" alt="the tiled board with four windows"></div><div class="ratio" style="--ratio:1; width:140px"><img src="img/sketch-lit-light.jpg" alt="the lit sketch"></div><div class="ratio" style="--ratio:4/5; width:120px"><div class="fill skeleton" style="border-radius:0"></div></div></div>`,
    do: ['reserve the space so nothing jumps'],
    dont: ['stretch a picture to fit'],
    a11y: ['every picture has alt text that says what it shows'],
    tokens: ['--well', '--r-lg'],
  },
  {
    group: C,
    id: 'scroll-area',
    title: 'scroll area',
    lede: 'a box that scrolls on its own, with a thin bar in the edge colour.',
    demo: `
<div class="scroll-area on-surface" style="width:300px; height:180px; padding:12px" tabindex="0" role="region" aria-label="job output">${Array.from({ length: 24 }, (_, n) => `<div style="font:12px/1.7 var(--mono); color:var(--muted)">[${String(n).padStart(2, '0')}] compiled module ${(n * 7) % 31}</div>`).join('')}</div>`,
    do: [
      'keep scroll from spilling to the page (<code>overscroll-behavior</code>)',
    ],
    dont: ['replace the platform scrollbar with a custom one'],
    keys: [['↑ ↓ Page Up Page Down', 'scroll it once focused']],
    a11y: ['a focusable, labelled region, so keyboards can scroll it'],
    tokens: ['--edge'],
  },
  {
    group: C,
    id: 'resizable',
    title: 'resizable',
    lede: "two panes and a handle between them, as albedo's tiles split.",
    demo: `
<div class="resizable" style="width:100%; height:200px">
  <div class="pane-part" id="rz-a" style="padding:14px; background:var(--surface)"><b>chat</b><p style="color:var(--muted); margin:6px 0 0">drag the line, or focus it and use the arrows.</p></div>
  <div class="resize-handle" role="separator" tabindex="0" aria-orientation="vertical" aria-controls="rz-a" aria-valuenow="55" aria-valuemin="20" aria-valuemax="80" aria-label="resize chat and terminal"></div>
  <div class="pane-part" style="padding:14px; background:var(--well); font:12px var(--mono); color:var(--muted)">~/Developer/albedo $</div>
</div>`,
    do: ['remember the size people chose'],
    dont: ['let a pane shrink until it is useless'],
    keys: [
      ['← →', 'move by 2%, with shift by 10%'],
      ['Home End', 'to the limits'],
      ['Enter', 'collapse, or restore'],
    ],
    a11y: ['a focusable <code>separator</code> with its value, min and max'],
    tokens: ['--line', '--accent', '--focus'],
  },
  {
    group: C,
    id: 'direction',
    title: 'direction',
    lede: 'every part is written with logical sides, so it mirrors whole for right-to-left languages.',
    demo: `
<div style="display:grid; gap:12px; width:min(460px,100%)">
  <div class="segmented" role="radiogroup" aria-label="direction" data-toggle-group id="dir-pick"><button role="radio" aria-checked="true" value="ltr">left to right</button><button role="radio" aria-checked="false" value="rtl">right to left</button></div>
  <div id="dir-box" class="on-surface" style="display:grid; gap:12px" lang="ar">
    <nav class="breadcrumb" aria-label="example"><ol><li><a href="#">اللوحة</a></li><li><span aria-current="page">نظام التصميم</span></li></ol></nav>
    <label class="input-group">${i('search')}<input placeholder="ابحث في الجلسات" aria-label="search"></label>
    <div class="demo-row"><button class="btn" data-variant="primary">${i('plus')}جلسة جديدة</button><input type="checkbox" role="switch" class="switch" checked aria-label="example switch"><span class="badge" data-tone="accent">جديد</span></div>
  </div>
</div>`,
    after(el) {
      $('#dir-pick', el).addEventListener(
        'change',
        (e) => ($('#dir-box', el).dir = e.detail),
      );
    },
    do: [
      'write <code>inset-inline-start</code>, <code>padding-inline</code> and <code>margin-inline</code>',
    ],
    dont: [
      'write left and right for anything that follows the reading direction',
    ],
    a11y: [
      'arrows that mean “next” follow the direction too: in tabs, calendars and sliders',
    ],
    tokens: ['dir', ':dir(rtl)'],
  },

  {
    group: S,
    id: 'progress',
    title: 'progress',
    lede: 'how far a known job has come, or that an unknown one is moving.',
    demo: `
<div style="display:grid; gap:16px; width:min(420px,100%)">
  <div class="field"><span class="label" id="pg1">uploading 3 files <span class="opt">62%</span></span><div class="progress" role="progressbar" aria-labelledby="pg1" aria-valuenow="62" aria-valuemin="0" aria-valuemax="100" style="--v:62%"><span></span></div></div>
  <div class="field"><span class="label" id="pg2">context <span class="opt">91% of 200k</span></span><div class="progress" data-tone="warning" role="progressbar" aria-labelledby="pg2" aria-valuenow="91" style="--v:91%"><span></span></div></div>
  <div class="field"><span class="label" id="pg3">building the web client</span><div class="progress" role="progressbar" aria-labelledby="pg3"><span></span></div></div>
</div>`,
    do: ['show the number when it is known'],
    dont: ['fake a percentage'],
    a11y: ['<code>role="progressbar"</code>; without a value it reads as busy'],
    tokens: ['--field', '--accent', '--warning'],
  },
  {
    group: S,
    id: 'spinner',
    title: 'spinner',
    lede: "something is happening right here and will not take long. albedo's own work shows its face instead.",
    demo: `
<span class="spinner" data-size="sm" role="status" aria-label="loading"></span><span class="spinner" role="status" aria-label="loading"></span><span class="spinner" data-size="lg" role="status" aria-label="loading"></span>
<button class="btn" aria-busy="true"><span class="spinner"></span><span>saving</span></button>
<span style="display:inline-flex; gap:8px; align-items:center; color:var(--muted)"><span class="face-live face"><span data-on>(・ω・)</span><span>(・ω・)ノ</span><span>(・ω・)~</span><span>(・ω・)ゞ</span></span>albedo is working</span>`,
    do: ['spin fast; a quick spinner makes the wait feel shorter'],
    dont: ['put one in the middle of content; use a skeleton'],
    a11y: [
      'each has a status role and a name',
      'under reduced motion it turns slowly instead of stopping',
    ],
    tokens: ['currentColor'],
  },
  {
    group: S,
    id: 'loading',
    title: 'loading',
    lede: 'a wait with a name. it sits under what has already arrived, or fills an area that has nothing yet.',
    demo: live('demo'),
    do: [
      'show each answer as it lands and name what is still on its way',
      'use <code>fill</code> only when there is nothing else to show',
    ],
    dont: ['hold a whole list back for its slowest source'],
    a11y: [
      'a status role, so the words are read out when it appears',
      'the clock is decorative; the words say everything',
    ],
    tokens: ['--muted', 'currentColor'],
    live: { demo: LoadingDemo },
    code: [['LoadingDemo.svelte', LoadingDemoSource]],
  },
  {
    group: S,
    id: 'skeleton',
    title: 'skeleton',
    lede: 'the shape of what is loading, in place, so nothing jumps when it arrives.',
    demo: `
<div class="on-surface" style="width:min(380px,100%); display:grid; gap:12px" role="status" aria-busy="true" aria-label="loading sessions">
  ${[1, 2, 3].map(() => `<div style="display:flex; gap:10px; align-items:center"><span class="skeleton" data-shape="circle" style="width:28px; height:28px"></span><div style="flex:1; display:grid; gap:6px"><span class="skeleton" data-shape="line" style="width:60%"></span><span class="skeleton" data-shape="line" style="width:35%"></span></div></div>`).join('')}
</div>`,
    do: ['match the real layout'],
    dont: ['show it for less than about 300ms; show nothing'],
    a11y: [
      'the container is <code>aria-busy</code> and named; the shapes are not read',
    ],
    tokens: ['--field', '--surface'],
  },
  // The parts the stats window and the yearly wrapped are built from.
  {
    group: ST,
    id: 'stat-tile',
    title: 'stat tile',
    lede: 'one number and what it counts, lifted on a card. the figure can be short; its title says it exactly.',
    demo: live('demo'),
    do: [
      'lay several in a grid that wraps',
      'put the exact figure in title when the shown one is rounded',
    ],
    dont: [
      'put a chart in one; that is a panel',
      'colour the figure; only a second line carries a tone',
    ],
    a11y: [
      'the figure, the label and the second line read in that order as plain text',
    ],
    tokens: ['--raised', '--rise', '--type-2xl', '--r-lg'],
    live: { demo: StatTileDemo },
    code: [['StatTileDemo.svelte', StatTileDemoSource]],
  },
  {
    group: ST,
    id: 'bar-list',
    title: 'bar list',
    lede: 'a ranking: names with their figure, and a bar under each as long as its share of the largest.',
    demo: live('demo'),
    do: [
      'sort it, most first',
      'say a share or a second figure in the note line',
    ],
    dont: [
      'start bars anywhere but zero',
      'use it for a few numbers that do not rank; use stat tiles',
    ],
    a11y: [
      'an ordered list named by <code>label</code>; each row reads its name and figure',
      'the bars are hidden from screen readers, since the figures say it',
    ],
    tokens: ['--accent', '--field', '--mono', '--r-full'],
    live: { demo: BarListDemo },
    code: [['BarListDemo.svelte', BarListDemoSource]],
  },
  {
    group: ST,
    id: 'calendar-heatmap',
    title: 'calendar heatmap',
    lede: 'days as squares, a column a week from monday, as deep in the accent as their share of the busiest day.',
    demo: live('demo'),
    do: [
      'say the busiest day in words beside it',
      'start the scroll at the newest weeks',
    ],
    dont: ['use more than four depths; the eye cannot rank more'],
    keys: [
      ['← →', 'a week back or on'],
      ['↑ ↓', 'a day back or on'],
      ['Home End', 'the first or last day'],
    ],
    a11y: [
      'a labelled group with one square in the tab order; each square is a button named by its day in words',
      'pointing changes the line under it; a picked day is said once, politely',
    ],
    tokens: ['--accent', '--field', '--ring'],
    live: { demo: CalendarHeatmapDemo },
    code: [['CalendarHeatmapDemo.svelte', CalendarHeatmapDemoSource]],
  },
  {
    group: ST,
    id: 'punchcard',
    title: 'punchcard and hour bars',
    lede: 'when things happen: the week by the hour as dots, or one day by the hour as columns.',
    demo: live('punch') + '<div style="height:24px"></div>' + live('bars'),
    do: ['name the finding in its label: the busiest hour, the chronotype'],
    dont: [
      'ask anyone to read an exact count off it; titles carry those for the curious',
    ],
    a11y: [
      'each is one image to a screen reader, named by its <code>label</code>',
      'every dot and column has a title with its exact count',
    ],
    tokens: ['--accent', '--faint', '--type-2xs'],
    live: { punch: PunchcardDemo, bars: [PunchcardDemo, { bars: true }] },
    code: [['PunchcardDemo.svelte', PunchcardDemoSource]],
  },
  {
    group: ST,
    id: 'count-up',
    title: 'count up',
    lede: 'a number that counts up to itself when it appears, easing out over about a second.',
    demo: live('demo'),
    do: ['use it once, for the headline figure of a card'],
    dont: ['count a number that updates while you read it'],
    a11y: [
      'screen readers get the final figure at once; the counting digits are hidden from them',
      'with reduced motion it shows the final figure',
    ],
    tokens: ['--ease-out'],
    live: { demo: CountUpDemo },
    code: [['CountUpDemo.svelte', CountUpDemoSource]],
  },
  {
    group: ST,
    id: 'progress-bar',
    title: 'progress bar',
    lede: 'how far something long has got: a fill along a thin track, or a sliding stripe before there is a total.',
    demo: live('demo'),
    do: [
      'say what is happening in words beside it; the bar only says how far',
      'pass null until the total is known, rather than a guess',
    ],
    dont: ['use it for a share of a limit; that is a meter'],
    a11y: [
      'a <code>progressbar</code> named by <code>label</code>, with its percent, or <code>valuetext</code> when given; no value while the total is unknown',
      'with reduced motion the fill jumps instead of easing and the stripe stands still across the track',
    ],
    tokens: ['--field', '--accent', '--edge', '--r-full'],
    live: { demo: ProgressBarDemo },
    code: [['ProgressBarDemo.svelte', ProgressBarDemoSource]],
  },
  {
    group: ST,
    id: 'confetti',
    title: 'confetti',
    lede: 'little glyphs in the theme’s colours falling over a box for a few seconds. for an ending worth it.',
    demo: live('demo'),
    do: ['save it for the end of something, once'],
    dont: ['use it to confirm an ordinary action'],
    a11y: [
      'decoration: hidden from screen readers',
      'nothing falls with reduced motion',
    ],
    tokens: [
      '--accent',
      '--you',
      '--subagent',
      '--peer',
      '--warning',
      '--success',
    ],
    live: { demo: ConfettiDemo },
    code: [['ConfettiDemo.svelte', ConfettiDemoSource]],
  },
  {
    group: ST,
    id: 'story',
    title: 'story and story card',
    lede: 'cards one at a time with a bar each along the top that fills while the card stays. the yearly wrapped is one.',
    demo: live('demo'),
    do: [
      'write each card around one figure, with a kicker, a sentence or two and a kaomoji',
      'let the last card stay, with a way on',
    ],
    dont: ['put more than one decision on a card', 'hide the pause'],
    keys: [
      ['→', 'the next card'],
      ['←', 'the card before'],
      ['Space', 'pauses or plays, unless a button has the focus'],
    ],
    a11y: [
      'a region named by <code>label</code> whose buttons are the tab stops; the arrows and space work from any of them, and from a card after a press on it',
      'each card is a group named “n of count” whose words are read politely as it comes',
      'a visible pause button, so nothing moves on that you cannot stop',
      'a press on the left third goes back and anywhere else goes on, except on a control inside the card',
      'with reduced motion cards fade in without moving',
    ],
    tokens: ['--type-display', '--surface', '--accent', '--face'],
    live: { demo: StoryDemo },
    code: [['StoryDemo.svelte', StoryDemoSource]],
  },
  {
    group: ST,
    id: 'share-card',
    title: 'share card',
    lede: 'a picture to post, 1200 by 675: a few figures in the page’s own colours, drawn in the browser, saved as a png or copied.',
    demo: live('demo'),
    do: [
      'put four figures on it at most, and the one thing worth bragging about big',
      'copy words beside the picture, so a paste into a text field still says it',
    ],
    dont: [
      'load a font or picture from the network for it; it must work offline',
    ],
    keys: [['Tab', 'reaches save and copy']],
    a11y: [
      'the preview is an image named by <code>label</code>, which says every figure on it',
      'save and copy say what happened once, politely',
      'copy shows only where the browser has a clipboard; it falls back to the words when pictures cannot go on it',
    ],
    tokens: ['--surface', '--raised', '--accent', '--accent-soft', '--you'],
    live: { demo: ShareCardDemo },
    code: [['ShareCardDemo.svelte', ShareCardDemoSource]],
  },
];
