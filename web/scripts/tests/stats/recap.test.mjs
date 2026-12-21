// The yearly recap's words come from these: a chronotype named by the wrong
// rule, a card for a fact that is zero, or a wrapped that opens by itself
// when it should not shows only in December against a year of history.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const read = async (path) =>
  stripTypeScriptTypes(
    await readFile(
      new URL(`../../../src/lib/${path}`, import.meta.url),
      'utf8',
    ),
  );
const format = moduleURL(await read('ui/format.ts'));
const usage = moduleURL(
  (await read('usage/usage.ts')).replace("'../ui/format'", `'${format}'`),
);
const {
  badges,
  chronotype,
  conductor,
  rhythm,
  shareSummary,
  shareText,
  dayWords,
  favouriteTool,
  favouriteWeekday,
  folderName,
  homePath,
  hourWords,
  offerStep,
  progressPercent,
  progressShare,
  progressWords,
  shortText,
  shouldOffer,
  thinkingWords,
  wrappedCards,
  wrappedSeason,
} = await import(
  moduleURL(
    (await read('usage/recap.ts'))
      .replace("'./usage'", `'${usage}'`)
      .replace("'../ui/format'", `'${format}'`),
  )
);

const flat = (level) => Array.from({ length: 24 }, () => level);

function report(totals = {}, extra = {}) {
  return {
    generated_at: '2026-12-20T07:45:00Z',
    utc_offset_minutes: -300,
    year: 2026,
    first_activity_at: '2026-10-03T23:31:13Z',
    totals: {
      sessions: 10,
      typed_messages: 40,
      turns_completed: 80,
      turns_failed: 1,
      turns_interrupted: 2,
      turns_abandoned: 0,
      stops: 3,
      cells: 500,
      tool_calls: 520,
      subagents: 0,
      subagent_parents: 0,
      max_agent_depth: 0,
      thought_ms: 0,
      active_days: 20,
      longest_streak_days: 4,
      provider_calls: 600,
      provider_errors: 5,
      input_tokens: 1000,
      cached_input_tokens: 900,
      output_tokens: 2_000_000,
      reasoning_tokens: 0,
      ...totals,
    },
    longest_streak: null,
    busiest_day: { date: '2026-11-05', turns: 30, typed_messages: 9 },
    days: [],
    hours: flat(10),
    punchcard: Array.from({ length: 7 }, () => flat(1)),
    models: [
      { model: 'claude-opus-5-5', calls: 600, output_tokens: 2_000_000 },
    ],
    workspaces: [{ path: '/Users/ana/Developer/albedo', sessions: 7 }],
    tools: [
      { name: 'python', calls: 500 },
      { name: 'web_search', calls: 20 },
    ],
    longest_sessions: [],
    extension_facts: [],
    ...extra,
  };
}
const wrapped = (extra = {}) => ({
  year: 2026,
  status: 'ready',
  available: true,
  seen: false,
  seen_at: null,
  computed_at: '2026-12-20T07:45:00Z',
  report: report(),
  kaomoji: null,
  failure: null,
  progress: null,
  ...extra,
});

test('the chronotype rules are tried in order: lighthouse, night owl, early bird, sunbeam', () => {
  assert.equal(chronotype(flat(10)).id, 'lighthouse');
  // One quiet hour, under 60% of the mean, and it is no longer a lighthouse.
  const quiet = flat(10);
  quiet[3] = 5;
  quiet[15] = 12;
  assert.equal(chronotype(quiet).id, 'sunbeam');
  const owl = flat(2);
  for (const hour of [0, 1, 2, 3, 4, 5]) owl[hour] = 12;
  assert.equal(chronotype(owl).id, 'night-owl');
  const bird = flat(2);
  bird[9] = 40;
  assert.equal(chronotype(bird).id, 'early-bird');
  const day = flat(2);
  day[15] = 40;
  assert.equal(chronotype(day).id, 'sunbeam');
  assert.equal(chronotype(flat(0)).id, 'sunbeam');
});

// A day of hours, midnight first, with `set` overriding some of them.
const day = (base, set = {}) =>
  Array.from({ length: 24 }, (_, hour) => set[hour] ?? base);
const sum = (values) => values.reduce((total, value) => total + value, 0);

test('a lighthouse is no hour under 60% of the mean, exactly at it included', () => {
  // 240 in all, so 60% of the mean is 6; the 14 at 3pm keeps every later rule away.
  const even = day(10, { 12: 6, 15: 14 });
  assert.equal(sum(even), 240);
  assert.equal(chronotype(even).id, 'lighthouse');
  const under = day(10, { 12: 5, 15: 15 });
  assert.equal(sum(under), 240);
  assert.equal(chronotype(under).id, 'sunbeam');
});

test('the 3am philosopher peaks at 1, 2 or 3am, and comes before the night owl', () => {
  for (const peak of [1, 2, 3])
    assert.equal(chronotype(day(2, { [peak]: 40 })).id, 'philosopher');
  assert.equal(chronotype(day(2, { 0: 40 })).id, 'night-owl');
  assert.equal(chronotype(day(2, { 4: 40 })).id, 'night-owl');
  // A lighthouse whose busiest hour is 2am stays a lighthouse.
  assert.equal(chronotype(day(10, { 2: 12 })).id, 'lighthouse');
});

test('a night owl needs more than a quarter of messages before 6am', () => {
  const quarter = day(10, { 12: 0, 15: 20 });
  assert.equal(sum(quarter.slice(0, 6)) * 4, sum(quarter));
  assert.equal(chronotype(quarter).id, 'sunbeam');
  assert.equal(chronotype(day(10, { 4: 11, 12: 0, 15: 20 })).id, 'night-owl');
});

const dates = (count, step = 1, from = '2026-10-01') =>
  Array.from({ length: count }, (_, at) =>
    new Date(Date.parse(`${from}T00:00:00Z`) + at * step * 86_400_000)
      .toISOString()
      .slice(0, 10),
  );
function rhythmic({ active = 20, punchcard, turns, days } = {}) {
  const listed = days ?? dates(turns?.length ?? active, 2);
  return report(
    { active_days: active },
    {
      punchcard: punchcard ?? Array.from({ length: 7 }, () => day(1)),
      days: listed.map((date, at) => ({
        date,
        turns: turns?.[at] ?? 5,
        typed_messages: 1,
      })),
    },
  );
}
const weekdays = (weekday, weekend) => [
  ...Array.from({ length: 5 }, () => day(0, { 9: weekday })),
  day(0, { 9: weekend }),
  day(0, { 9: weekend }),
];

test('no rhythm under 14 active days, and one at 14', () => {
  const warrior = weekdays(12, 30);
  assert.equal(rhythm(rhythmic({ active: 13, punchcard: warrior })), null);
  assert.equal(
    rhythm(rhythmic({ active: 14, punchcard: warrior })).id,
    'weekend-warrior',
  );
});

test('a weekend warrior types at least 40% on saturday and sunday', () => {
  // 60 on weekdays and 40 at the weekend: exactly 40%.
  assert.equal(
    rhythm(rhythmic({ punchcard: weekdays(12, 20) })).id,
    'weekend-warrior',
  );
  // 61 and 39: under, and the evenly spread days make no other rhythm.
  const under = weekdays(12, 20);
  under[0][9] = 13;
  under[6][9] = 19;
  assert.deepEqual(
    [sum(under.slice(0, 5).map(sum)), sum(under.slice(5).map(sum))],
    [61, 39],
  );
  assert.equal(rhythm(rhythmic({ punchcard: under })), null);
});

test('a sprinter holds 40% of turns in the busiest tenth of active days', () => {
  // 20 days: the busiest two hold 80 of 200.
  const sprint = [40, 40, ...Array(12).fill(7), ...Array(6).fill(6)];
  assert.equal(sum(sprint), 200);
  assert.equal(rhythm(rhythmic({ turns: sprint })).id, 'sprinter');
  // 79 of 199 is just under.
  const short = [40, 39, ...Array(12).fill(7), ...Array(6).fill(6)];
  assert.equal(rhythm(rhythmic({ turns: short })), null);
  // At least one day, however few there are.
  assert.equal(rhythm(rhythmic({ turns: [9, 1, 1, 1, 1] })).id, 'sprinter');
});

test('a steady stream is active on 75% of the days from first to last', () => {
  // 15 active days across a span of 20, then of 21.
  const span = (length) => [...dates(14), dates(length).at(-1)];
  assert.equal(
    rhythm(rhythmic({ active: 15, days: span(20) })).id,
    'steady-stream',
  );
  assert.equal(rhythm(rhythmic({ active: 15, days: span(21) })), null);
});

test('a conductor has at least one subagent for every session of their own', () => {
  const ratio = (sessions, subagents) =>
    conductor(report({ sessions, subagents }))?.id ?? null;
  assert.equal(ratio(10, 5), 'conductor');
  assert.equal(ratio(9, 4), null);
  assert.equal(ratio(0, 0), null);
  assert.equal(ratio(1, 1), 'conductor');
});

test('ana’s 2026 is a lighthouse, a steady stream and a conductor', async () => {
  const real = JSON.parse(
    await readFile(new URL('./stats-2026.json', import.meta.url), 'utf8'),
  );
  const year = report(real.totals, {
    hours: real.hours,
    punchcard: real.punchcard,
    days: real.days,
  });
  assert.equal(chronotype(year.hours).id, 'lighthouse');
  assert.deepEqual(
    badges(year).map((badge) => badge.id),
    ['steady-stream', 'conductor'],
  );
});

test('the share picture and its words carry the year, the figures and the badges', () => {
  const summary = shareSummary(
    wrapped({
      report: report({ sessions: 10, subagents: 6 }),
      kaomoji: {
        total: 9,
        distinct: 2,
        top: [{ kaomoji: '(˶ᵔ ᵕ ᵔ˶)', count: 7 }],
      },
    }),
  );
  assert.deepEqual(
    summary.figures.map((entry) => entry.label),
    ['messages typed', 'tokens written', 'longest streak', 'model of the year'],
  );
  assert.deepEqual(
    summary.badges.map((badge) => badge.id),
    ['conductor'],
  );
  assert.match(summary.alt, /also the conductor/);
  const text = shareText(summary);
  assert.match(text, /^my 2026 with albedo ✧\n/);
  assert.match(text, /the lighthouse · the conductor/);
  assert.match(text, /kaomoji of the year: \(˶ᵔ ᵕ ᵔ˶\)/);
  assert.match(text, /@albedo\.sh$/);
  assert.equal(shareSummary(wrapped({ report: null })), null);
});

test('days, hours, paths and sizes are written the way the cards say them', () => {
  assert.equal(dayWords('2026-11-05'), 'november 5');
  assert.equal(dayWords('2026-01-01'), 'january 1');
  assert.deepEqual([0, 9, 12, 17].map(hourWords), [
    '12am',
    '9am',
    '12pm',
    '5pm',
  ]);
  assert.equal(homePath('/Users/ana/Developer/albedo'), '~/Developer/albedo');
  assert.equal(homePath('/home/ana'), '~');
  assert.equal(homePath('/tmp/apaste'), '/tmp/apaste');
  assert.equal(folderName('/Users/ana/Developer/albedo/'), 'albedo');
  assert.equal(folderName('/Users/ana'), '~');
  assert.equal(shortText(99_563_498), '99.6m');
  assert.equal(shortText(48_031_768_825), '48b');
  assert.equal(shortText(980), '980');
  assert.equal(thinkingWords(659_018_471), '7.6 days');
  assert.equal(thinkingWords(5_400_000), '1.5 hours');
  assert.equal(thinkingWords(90_000), '2 minutes');
});

test('favourites skip python and empty rows', () => {
  assert.equal(favouriteTool(report().tools).name, 'web_search');
  assert.equal(favouriteTool([{ name: 'python', calls: 9 }]), null);
  const card = Array.from({ length: 7 }, () => flat(0));
  assert.equal(favouriteWeekday(card), null);
  card[2][3] = 5;
  assert.equal(favouriteWeekday(card), 'wednesday');
});

test('a year opens by itself only when offered, unseen and with a snapshot', () => {
  assert.equal(shouldOffer(wrapped()), true);
  assert.equal(shouldOffer(wrapped({ seen: true })), false);
  assert.equal(shouldOffer(wrapped({ available: false })), false);
  // Counting again, yesterday's snapshot plays at once.
  assert.equal(shouldOffer(wrapped({ status: 'computing' })), true);
  assert.equal(shouldOffer(wrapped({ status: 'failed' })), false);
  assert.equal(shouldOffer(wrapped({ report: null })), false);
  assert.equal(wrappedSeason(new Date(2026, 11, 1)), true);
  assert.equal(wrappedSeason(new Date(2026, 10, 30, 23, 59)), false);
});

test('an untouched page opens the year while it counts; a touched one waits for the toast', () => {
  const counting = wrapped({
    status: 'computing',
    report: null,
    progress: { phase: 'gathering', done: 10, total: 40 },
  });
  assert.equal(offerStep(wrapped(), false), 'story');
  assert.equal(offerStep(wrapped(), true), 'toast');
  assert.equal(offerStep(counting, false), 'loading');
  assert.equal(offerStep(counting, true), 'wait');
  // Counting again with yesterday's snapshot, that one plays.
  assert.equal(offerStep({ ...counting, report: report() }, false), 'story');
  assert.equal(offerStep({ ...counting, seen: true }, false), 'stop');
  assert.equal(offerStep({ ...counting, available: false }, false), 'stop');
  assert.equal(offerStep(wrapped({ status: 'failed' }), false), 'stop');
});

test('the loading card says the phase in words and never rounds up to done', () => {
  const at = (phase, done, total) => ({ phase, done, total });
  assert.equal(progressShare(null), null);
  assert.equal(progressShare(at('gathering', 0, 0)), null);
  assert.equal(progressShare(at('counting', 30, 40)), 0.75);
  assert.equal(progressShare(at('counting', 50, 40)), 1);
  assert.equal(progressPercent(0.999), '99%');
  assert.equal(progressPercent(0.634), '63%');
  assert.equal(
    progressWords(at('gathering', 1, 2), 2026),
    'reading older history for the hourly counts',
  );
  assert.equal(
    progressWords(at('counting', 1, 2), 2026),
    'counting kaomoji in 2026’s messages',
  );
  assert.equal(progressWords(null, 2026), 'getting started');
});

test('the story leaves out cards with nothing to say and always ends on the question', () => {
  const ids = wrappedCards(wrapped()).map((card) => card.id);
  assert.deepEqual(ids, [
    'intro',
    'messages',
    'tokens',
    'cache',
    'model',
    'chronotype',
    'streak',
    'python',
    'home',
    'bloopers',
    'finale',
    'mascot',
  ]);
  const busy = wrappedCards(
    wrapped({
      report: report(
        { subagents: 3, subagent_parents: 1, max_agent_depth: 2 },
        {
          extension_facts: [
            {
              extension: 'paperclips',
              id: 'paperclips.filed',
              label: 'paperclips filed',
              value: 4,
            },
          ],
        },
      ),
      kaomoji: {
        total: 9,
        distinct: 2,
        top: [{ kaomoji: '(˶ᵔ ᵕ ᵔ˶)', count: 7 }],
      },
    }),
  ).map((card) => card.id);
  for (const id of ['subagents', 'made', 'kaomoji'])
    assert.ok(busy.includes(id), id);
  assert.ok(busy.indexOf('kaomoji') > busy.indexOf('bloopers'));
  assert.deepEqual(busy.slice(-2), ['finale', 'mascot']);
  assert.deepEqual(wrappedCards(wrapped({ report: null })), []);
});

test('the jokes are made of the numbers', () => {
  const words = (card) =>
    card.lines
      .flat()
      .map((part) => (typeof part === 'string' ? part : part.strong))
      .join('');
  const cards = wrappedCards(
    wrapped({
      report: report({ output_tokens: 99_563_498, thought_ms: 659_018_471 }),
    }),
  );
  const tokens = cards.find((card) => card.id === 'tokens');
  assert.match(words(tokens), /128 copies of war and peace/);
  assert.match(words(tokens), /7\.6 days just thinking/);
  const cache = cards.find((card) => card.id === 'cache');
  assert.deepEqual(cache.headline, { count: 90, style: 'percent' });
  const streak = cards.find((card) => card.id === 'streak');
  assert.match(words(streak), /what happened on november 5\?/);
  // A model's share is of every provider call, as the terminal says it.
  const model = cards.find((card) => card.id === 'model');
  assert.equal(words(model), 'every single call. a loyal year.');
  const opus = wrappedCards(
    wrapped({
      report: report(
        { provider_calls: 161_712 },
        {
          models: [
            { model: 'claude-opus-5-5', calls: 95_537, output_tokens: 1 },
            { model: 'gpt-6.1-sol', calls: 12_231, output_tokens: 1 },
          ],
        },
      ),
    }),
  ).find((card) => card.id === 'model');
  assert.match(words(opus), /^59\.1% of every call/);
  const home = cards.find((card) => card.id === 'home');
  assert.match(words(home), /very meta/);
  const namespaced = wrappedCards(
    wrapped({
      report: report(
        { provider_calls: 100 },
        {
          models: [
            {
              model: 'accounts/fireworks/routers/deepseek-v4p1-flash-1214',
              calls: 100,
              output_tokens: 1,
            },
          ],
        },
      ),
    }),
  ).find((card) => card.id === 'model');
  assert.deepEqual(namespaced.headline, {
    words: 'deepseek-v4p1-flash-1214',
  });
  // Every card wears a kaomoji, and every word is lowercase.
  for (const card of cards) {
    assert.ok(card.kaomoji, card.id);
    assert.equal(words(card), words(card).toLowerCase(), card.id);
  }
});
