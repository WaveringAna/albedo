// The design guide's accessibility notes are the spec for the parts it shows.
// Render the real components on the server and check that the markup carries
// what the notes promise to a screen reader: the roles, names and native
// controls. Keys and focus are browser behaviour; these check the tree.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compile } from 'svelte/compiler';
import { createRawSnippet } from 'svelte';
import { render } from 'svelte/server';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const source = new URL('../../../src/lib/', import.meta.url);

// Modules that read the page or the clock at import, replaced by still ones.
const stubs = new Map([
  [
    'transcript/live.svelte.ts',
    `export const clock = { tick: 0, use() {} };
     export const motion = { reduced: false };
     export const liveMood = () => 'working';
     export const liveFrames = () => ['(・ω・)', '(・ω・)ﾉ'];`,
  ],
  ['ui/prefs.svelte.ts', 'export const prefs = { animateFaces: true };'],
  ['ui/markdown.ts', 'export const highlightCode = async () => [];'],
  [
    'transcript/tracelink.svelte.ts',
    'export const traceLink = { entry: null };',
  ],
  [
    'transcript/transcript.svelte.ts',
    'export const jsonField = (entry, field) => entry[field];',
  ],
]);

const loaded = new Map();
/** A data URL for a component or module under src/lib, its imports resolved. */
async function load(url) {
  const path = url.href.slice(source.href.length);
  if (loaded.has(path)) return loaded.get(path);
  let code;
  if (stubs.has(path)) code = stubs.get(path);
  else if (path.endsWith('.svelte'))
    code = compile(await readFile(url, 'utf8'), {
      filename: path,
      generate: 'server',
    }).js.code;
  else
    code = stripTypeScriptTypes(await readFile(url, 'utf8'), {
      mode: 'transform',
    });
  const imports = [...code.matchAll(/from (['"])(\.{1,2}\/.*?)\1/g)];
  for (const [whole, , specifier] of imports) {
    const target = await resolve(new URL(specifier, url));
    code = code.replace(whole, `from ${JSON.stringify(await load(target))}`);
  }
  code = code.replace(
    /from (['"])(svelte[^'"]*)\1/g,
    (_, _quote, name) => `from ${JSON.stringify(import.meta.resolve(name))}`,
  );
  const made = moduleURL(code);
  loaded.set(path, made);
  return made;
}
async function resolve(url) {
  for (const suffix of ['', '.ts', '.svelte.ts']) {
    const candidate = new URL(url.href + suffix);
    try {
      await readFile(candidate);
      return candidate;
    } catch {}
  }
  throw new Error(`cannot resolve ${url.href}`);
}
async function component(path) {
  return (await import(await load(new URL(path, source)))).default;
}

const QuestionDock = await component('chat/QuestionDock.svelte');
const LiveFace = await component('LiveFace.svelte');
const SearchCard = await component('SearchCard.svelte');
const ToolStep = await component('chat/ToolStep.svelte');
const Story = await component('ui/parts/Story.svelte');
const CalendarHeatmap = await component('ui/parts/CalendarHeatmap.svelte');
const BarList = await component('ui/parts/BarList.svelte');
const CountUp = await component('ui/parts/CountUp.svelte');
const ProgressBar = await component('ui/parts/ProgressBar.svelte');
const Toast = await component('ui/parts/Toast.svelte');
const Punchcard = await component('ui/parts/Punchcard.svelte');
const ShareCard = await component('ui/parts/ShareCard.svelte');

const set = {
  id: 'set',
  title: 'field edges',
  blocking: true,
  questions: [
    {
      id: 'edges',
      label: 'edges',
      question: 'should every field get the edge?',
      options: [
        { label: 'every field', description: 'one rule' },
        { label: 'only the composer' },
      ],
      recommended: [0],
      multi: false,
    },
    {
      id: 'where',
      label: 'where',
      question: 'where does it show?',
      options: [{ label: 'fields' }, { label: 'menus' }],
      recommended: [],
      multi: true,
    },
  ],
};
function dock(activeIdx, selected) {
  const questions = {
    activeSet: set,
    activeIdx,
    sets: [set],
    collapsed: false,
    submitting: false,
    error: '',
    draft: () => ({ selected, custom: '', useCustom: false }),
    answeredCount: () => 0,
    isAnswered: () => false,
  };
  return render(QuestionDock, { props: { questions } }).body;
}

test('the question dock is a form whose options are radios in a fieldset named by the question', () => {
  const html = dock(0, [1]);
  assert.match(html, /<form[^>]* aria-label="field edges"/);
  assert.match(
    html,
    /<fieldset[^>]*>(<!---->|\s)*<legend[^>]*>should every field get the edge\?<\/legend>/,
  );
  const radios = [...html.matchAll(/<input type="radio"[^>]*>/g)].map(
    ([tag]) => tag,
  );
  assert.equal(radios.length, 2);
  assert.ok(radios.every((tag) => tag.includes('name="set:edges"')));
  assert.deepEqual(
    radios.map((tag) => / checked/.test(tag)),
    [false, true],
  );
  // Each radio is named by its own label: the words of its row.
  assert.match(html, /<label class="opt-row[^"]*"[^>]*><input type="radio"/);
  // The custom row's circle is drawn, not a control.
  assert.match(html, /<span class="opt-ctrl[^"]*" aria-hidden="true">/);
});

test('a question that takes several answers offers checkboxes', () => {
  const html = dock(1, [0]);
  const boxes = html.match(/<input type="checkbox"[^>]*>/g) ?? [];
  assert.equal(boxes.length, 2);
  assert.match(boxes[0], / checked/);
  assert.doesNotMatch(html, /type="radio"/);
});

test('a moving face is an image named for its mood, and its frames are not read', () => {
  const html = render(LiveFace, {
    props: { session: { id: 'session', fast: false }, label: true },
  }).body;
  assert.match(html, /<span[^>]* role="img" aria-label="working"/);
  assert.match(html, /<span class="word[^"]*" aria-hidden="true">working/);
  assert.match(html, /<span class="face kaomoji[^"]*" aria-hidden="true">/);
});

test('every tool step says its status in words: done, failed or running', () => {
  const step = (done, status) =>
    render(ToolStep, {
      props: {
        entry: {
          id: 'entry',
          content_complete: true,
          tool: { name: 'files.find', status, title: '--focus-ring web/src' },
        },
        name: 'files.find',
        done,
        transcript: {},
      },
    }).body;
  const said = (html) =>
    html
      .match(/<button class="line[^>]*>([\s\S]*?)<\/button>/)[1]
      .replace(/<[^>]+>/g, ' ')
      .split(/\s+/)
      .filter(Boolean);
  assert.ok(said(step(true, 'completed')).includes('done'));
  assert.ok(said(step(true, 'failed')).includes('failed'));
  assert.ok(said(step(false, null)).includes('running'));
  assert.match(
    step(true, 'completed'),
    /<span class="sr-only[^"]*">done<\/span>/,
  );
});

test('a cell is one disclosure, named by its intent or by its recorded actions', () => {
  const step = (name, trace, code = 'check(spacing)') =>
    render(ToolStep, {
      props: {
        entry: {
          id: 'cell',
          content_complete: true,
          tool: { name, status: 'completed', title: 'check spacing' },
          arguments: { code },
        },
        name,
        trace,
        workspace: '/work',
        done: true,
        transcript: {},
      },
    }).body;
  const trace = {
    calls: ['files.edit', 'files.find', 'files.read', 'files.ls', 'run'],
    activities: [
      { kind: 'search', target: 'gap' },
      { kind: 'read', target: '/work/style.css' },
      { kind: 'read', target: '/work/a.ts' },
      { kind: 'read', target: '/work/b.ts' },
      { kind: 'run', target: 'npm test' },
    ],
    changes: [{ path: 'style.css', kind: 'unavailable' }],
    truncated: false,
  };
  const html = step('python', trace);
  assert.equal(html.match(/<button /g).length, 1);
  const text = html
    .replace(/<[^>]+>/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  assert.equal(
    text,
    'files.find gap files.read a.ts, b.ts run npm test files.edit style.css done',
  );
  assert.match(step('python', { changes: trace.changes }), />edit</);
  assert.match(step('python', undefined), />python</);
  assert.match(
    step('python', { ...trace, activities: [], changes: [] }),
    />python</,
  );
  assert.match(step('external', trace), />external</);
  const titled = step('python', trace, '# check spacing\ncheck()');
  assert.equal(titled.match(/<button /g).length, 1);
  assert.equal(
    titled
      .replace(/<[^>]+>/g, ' ')
      .replace(/\s+/g, ' ')
      .trim(),
    'check spacing done',
  );
});

test('a search card field is a combobox over its listbox', () => {
  const html = render(SearchCard, {
    props: {
      placeholder: 'find a session',
      ariaControls: 'list',
      ariaActivedescendant: 'list-0',
      children: () => {},
    },
  }).body;
  const [field] = html.match(/<input[^>]*>/);
  assert.match(field, /role="combobox"/);
  assert.match(field, /aria-expanded="true"/);
  assert.match(field, /aria-controls="list"/);
  assert.match(field, /aria-activedescendant="list-0"/);
  assert.match(html, /id="list" role="listbox"/);
});

test('a story is a named region with a pause button, its card a group that says where it is', () => {
  const card = createRawSnippet((at) => ({
    render: () => `<p>card ${at()}</p>`,
  }));
  const html = render(Story, {
    props: { count: 3, index: 1, seconds: () => 6, label: 'wrapped', card },
  }).body;
  assert.match(
    html,
    /<section[^>]* aria-roledescription="story" aria-label="wrapped" tabindex="-1"/,
  );
  assert.match(html, /<button[^>]* aria-label="pause"/);
  assert.match(
    html,
    /role="group" aria-roledescription="card" aria-label="2 of 3" aria-live="polite"/,
  );
  assert.match(html, /<div class="bars[^"]*" aria-hidden="true">/);
});

test('a calendar heatmap is a named group with one day in the tab order, each named in words', () => {
  const html = render(CalendarHeatmap, {
    props: {
      days: [
        { date: '2026-11-04', value: 3 },
        { date: '2026-11-05', value: 9 },
      ],
      from: '2026-11-02',
      to: '2026-11-08',
      label: 'turns per day',
      describe: (date, value) => `${date}: ${value} turns`,
    },
  }).body;
  assert.match(html, /role="group" aria-label="turns per day"/);
  const days = html.match(/<button[^>]*>/g) ?? [];
  assert.equal(days.length, 7);
  assert.equal(days.filter((tag) => /tabindex="0"/.test(tag)).length, 1);
  assert.match(
    html,
    /<button[^>]* aria-label="2026-11-05: 9 turns" tabindex="0"/,
  );
  assert.match(html, /<p class="sr-only[^"]*" aria-live="polite">/);
});

test('a bar list is a named ordered list whose bars are not read', () => {
  const html = render(BarList, {
    props: {
      label: 'models by calls',
      items: [
        { key: 'a', label: 'opus', value: 9 },
        { key: 'b', label: 'sonnet', value: 3 },
      ],
    },
  }).body;
  assert.match(html, /<ol class="bar-list[^"]*" aria-label="models by calls"/);
  assert.equal(
    (html.match(/class="track[^"]*" aria-hidden="true"/g) ?? []).length,
    2,
  );
});

test('pictures of the hours are images named by their finding', () => {
  const html = render(Punchcard, {
    props: {
      rows: Array.from({ length: 7 }, () => Array(24).fill(1)),
      label: 'busiest on wednesdays',
    },
  }).body;
  assert.match(html, /role="img" aria-label="busiest on wednesdays"/);
});

test('a count up gives screen readers its final figure and hides the counting', () => {
  const html = render(CountUp, { props: { value: 1234 } }).body;
  assert.match(html, /<span aria-hidden="true">1,234<\/span>/);
  assert.match(html, /<span class="sr-only[^"]*">1,234<\/span>/);
});

test('a progress bar names itself and has a value only once it has a total', () => {
  const known = render(ProgressBar, {
    props: { value: 0.634, label: 'gathering 2026', valuetext: '63%' },
  }).body;
  assert.match(known, /role="progressbar"/);
  assert.match(known, /aria-label="gathering 2026"/);
  assert.match(known, /aria-valuenow="63"/);
  assert.match(known, /aria-valuetext="63%"/);
  const unknown = render(ProgressBar, {
    props: { value: null, label: 'getting started' },
  }).body;
  assert.doesNotMatch(unknown, /aria-valuenow/);
});

test('a toast is a status, a failure an alert, and its close button is named', () => {
  const ok = render(Toast, {
    props: { title: 'ready', ondismiss: () => {} },
  }).body;
  assert.match(ok, /role="status"/);
  assert.match(ok, /<button[^>]* aria-label="dismiss"/);
  const bad = render(Toast, {
    props: { title: 'failed', tone: 'danger', ondismiss: () => {} },
  }).body;
  assert.match(bad, /role="alert"/);
});

test('a share card preview is one image named by what it shows, and saving is a button', () => {
  const html = render(ShareCard, {
    props: {
      spec: { kicker: 'k', title: '2026', figures: [], mark: 'm' },
      label: 'albedo wrapped 2026. messages typed: 7,207',
      filename: 'a.png',
    },
  }).body;
  assert.match(
    html,
    /<div class="preview[^"]*" role="img" aria-label="albedo wrapped 2026\. messages typed: 7,207">/,
  );
  assert.match(html, /<canvas[^>]* aria-hidden="true"/);
  assert.match(html, /<button[^>]*>[\s\S]*save picture/);
});
