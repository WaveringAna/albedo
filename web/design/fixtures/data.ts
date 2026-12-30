// What the guide's daemon knows: a few sessions, their turns and the
// questions they wait on, typed against the API so a change to its shapes
// fails the guide's check.
import type { components } from '../../src/lib/api.gen';

type Schema = components['schemas'];
export type Session = Schema['Session'];
export type HistoryEntry = Schema['HistoryEntry'];

const minute = 60_000;
/** A time `minutes` before the page opened, so lists read "2m" and "1h". */
export const ago = (minutes: number) =>
  new Date(Date.now() - minutes * minute).toISOString();

function status(
  phase: Schema['SessionStatus']['phase'],
): Schema['SessionStatus'] {
  return {
    phase,
    run_id: phase === 'idle' ? null : 'run',
    interrupt_requested: phase === 'interrupting',
    blocking_reason: null,
  };
}

/** The last request's size: 62% of the model's 200k. */
const usage: Schema['Usage'] = {
  model: 'claude-opus-5',
  observed_at: ago(2),
  prompt_tokens: 124_000,
  cached_prompt_tokens: 118_000,
  cache_write_tokens: 6_000,
  completion_tokens: 900,
  total_tokens: 124_900,
  elapsed_ms: 9_000,
  tokens_per_second: 100,
  cache_fade: [],
};

function session(
  id: string,
  name: string,
  minutes: number,
  more: Partial<Session> = {},
): Session {
  return {
    configuration_etag: `"${id}"`,
    id,
    name,
    automatic_name: name,
    location: { host: null, user: null, path: '~/albedo', label: null },
    workspace: '/home/ana/albedo',
    parent_id: null,
    root_id: id,
    role: '',
    address: null,
    depth: 0,
    closed: false,
    created_at: ago(minutes + 30),
    activity_at: ago(minutes),
    provider_profile: 'anthropic',
    model: 'claude-opus-5',
    effort: 'high',
    fast: false,
    status: status('idle'),
    preview: { text: '', transcript_count: 12, truncated: false },
    preferences: { pinned: false, pin_order: null, archived: false, opens: 1 },
    current_progress: [],
    activity: {
      lines: [],
      output_scalars: 0,
      output_utf8_bytes: 0,
      observed_at: ago(minutes),
      latest_input: null,
      latest_answer: null,
    },
    cursor: null,
    creation: null,
    family_revision: '0',
    context_window: null,
    effective_selection: {
      extensions: {},
      skills: {},
      instructions: {},
      mcp: {},
    },
    kernel: {
      state: 'attached',
      stage: null,
      build: null,
      stale: false,
      staleness_reasons: [],
      running_jobs: [],
      live_job_count: 0,
      instance_id: null,
    },
    shell_commands: [],
    pending_inputs: [],
    input_order: 0,
    usage,
    active_output: [],
    history: { items: [], older: null, newer: null, high_water: 0 },
    glances: [],
    ...more,
  };
}

/** A session at work: its phase, and the last line of what it is doing. */
const busy = (
  id: string,
  phase: Schema['SessionStatus']['phase'],
  line: Schema['Activity']['lines'][number]['kind'] = 'tool',
) =>
  session(id, id, 0, {
    status: status(phase),
    activity: {
      lines: [{ kind: line, text: 'files.find --edge web/src/lib' }],
      output_scalars: 0,
      output_utf8_bytes: 0,
      observed_at: ago(0),
      latest_input: null,
      latest_answer: null,
    },
  });

/** Sessions another one started, by the session that started them. */
export const started: Record<string, Session[]> = {
  lead: [
    session('macos-build', 'fix the macos build', 0, {
      parent_id: 'lead',
      root_id: 'lead',
      depth: 1,
      created_at: ago(5.9),
      status: status('running'),
      activity: {
        lines: [{ kind: 'tool', text: 'nix flake check' }],
        output_scalars: 0,
        output_utf8_bytes: 0,
        observed_at: ago(0),
        latest_input: null,
        latest_answer: null,
      },
    }),
    session('canvas-review', 'review the shared canvas', 2, {
      created_at: ago(5.8),
      model: 'gpt-6-luna',
    }),
    session(
      'trace-export',
      'rebuild the trace export on the current main branch',
      1,
      {
        created_at: ago(5.7),
        status: {
          ...status('running'),
          blocking_reason: {
            code: 'sign_in',
            detail: 'waiting for a sign-in',
          },
        },
      },
    ),
    session('unread-text', 'mark unseen text in web sessions', 3, {
      created_at: ago(5.6),
      preferences: { pinned: false, pin_order: null, archived: true, opens: 2 },
    }),
  ],
};

/** A session's family, by the session at its root. */
export const families: Record<string, Session[]> = {
  lead: [
    started.lead[0],
    session('macos-linker', 'find what the linker drops', 0, {
      parent_id: 'macos-build',
      root_id: 'lead',
      depth: 2,
      created_at: ago(3),
      model: 'gpt-6-luna',
      status: status('running'),
      activity: {
        lines: [{ kind: 'tool', text: 'otool -L result/bin/albedo' }],
        output_scalars: 0,
        output_utf8_bytes: 0,
        observed_at: ago(0),
        latest_input: null,
        latest_answer: null,
      },
    }),
    session('old-notes', 'read the release notes', 40, {
      parent_id: 'lead',
      root_id: 'lead',
      depth: 1,
      closed: true,
    }),
  ],
};

const page = (
  id: string,
  title: string,
  session_id: string,
): Schema['Artifact'] => ({
  id,
  key: 'guide',
  title,
  version: 1,
  versions: 1,
  entry: 'index.html',
  session_id,
  session_name: null,
  session_deleted: false,
  workspace: '/home/ana/albedo',
  created_at: Date.now() - 180_000,
  updated_at: Date.now() - 120_000,
  bytes: 4096,
});

/** The artifacts sessions made. */
export const artifacts = [
  page('canvas-findings', 'shared canvas findings', 'canvas-review'),
  page('build-timeline', 'macos build timeline', 'macos-build'),
];

/** The sessions the rail lists, newest first. */
export const listed: Session[] = [
  session('fields', 'design system', 2),
  session('bonsai', 'bonsai cache tuning', 60, {
    location: { host: 'valefar', user: null, path: '~/bonsai', label: null },
    workspace: '/home/ana/bonsai',
    preferences: { pinned: true, pin_order: 0, archived: false, opens: 4 },
  }),
  session('working', 'focus ring', 4, { status: status('running') }),
  session('parity', 'mcp editor parity', 120),
  session('ghostty', 'ghostty light mode', 300, {
    location: { host: null, user: null, path: '~/dotfiles', label: null },
    workspace: '/home/ana/dotfiles',
  }),
  session('rebuild', 'valefar rebuild', 360, {
    location: { host: 'valefar', user: null, path: '~/ark', label: null },
    workspace: '/home/ana/ark',
  }),
];

/** Sessions the guide shows alone: a finished turn, and faces at work. */
export const sessions: Session[] = [
  ...listed,
  session('design', 'design system', 2),
  session('bubbles', 'design system', 3),
  session('lead', 'three at once', 1),
  ...started.lead,
  busy('preparing', 'preparing'),
  busy('thinking', 'generating', 'thinking'),
  busy('responding', 'generating', 'assistant'),
  busy('working-face', 'running'),
  busy('compacting', 'compacting'),
  busy('stopping', 'interrupting'),
];

let position = 0;
let turn = 0;
function entry(
  kind: HistoryEntry['kind'],
  minutes: number,
  content: HistoryEntry['content'],
  more: Partial<HistoryEntry> = {},
): HistoryEntry {
  position++;
  return {
    id: `e${position}`,
    position,
    kind,
    turn_id: `t${turn}`,
    input_id: null,
    created_at: ago(minutes),
    content,
    checkpoint_id: null,
    content_complete: true,
    tool: null,
    phase: null,
    ...more,
  };
}

const text = (value: string): HistoryEntry['content'] => [
  { kind: 'text', text: value },
];
/** What a person said, which starts a turn. */
const said = (minutes: number, words: string) => {
  turn++;
  return entry('user', minutes, text(words), { turn_type: 'user' });
};
const thought = (minutes: number, words: string, ms: number) =>
  entry('thinking', minutes, text(words), { thinking_duration_ms: ms });
const answered = (
  minutes: number,
  words: string,
  phase: HistoryEntry['phase'] = 'final',
) => entry('assistant', minutes, text(words), { phase });

/** A Python cell, titled by its first line, and the work recorded in its trace. */
function tool(
  minutes: number,
  binding: string,
  code: string,
  seconds: number,
  {
    failed = false,
    running = false,
    output = '',
    changes = [] as Schema['FileDiff'][],
    activities = [] as Schema['ToolActivity'][],
  } = {},
): HistoryEntry {
  const title = code.split('\n')[0].replace(/^#+\s*/, '');
  const started = new Date(Date.parse(ago(minutes)) - seconds * 1000);
  return entry(
    'tool',
    minutes,
    [
      { kind: 'json', field: 'arguments', value: { code } },
      ...(running
        ? []
        : [
            { kind: 'json' as const, field: 'result', value: output },
            {
              kind: 'trace' as const,
              trace: {
                activities,
                changes,
                calls: [binding],
                truncated: false,
              },
            },
          ]),
    ],
    {
      tool: {
        name: 'python',
        tool_call_id: `call-${position + 1}`,
        progress_call_id: null,
        title,
        status: running ? 'running' : failed ? 'failed' : 'completed',
        started_at: started.toISOString(),
      },
    },
  );
}

const diff = (
  path: string,
  lines: string[],
  added: number,
  removed: number,
): Schema['FileDiff'] => ({
  path,
  kind: 'diff',
  added,
  removed,
  diff: [`--- a/${path}`, `+++ b/${path}`, ...lines].join('\n'),
});

const ring = diff(
  'web/src/app.css',
  [
    '@@ -82,4 +82,5 @@',
    ' /* one ring for everything that takes focus */',
    '-  --focus-ring: color-mix(in oklab, var(--seed-accent) 45%, transparent);',
    '+  --ring: 2px solid var(--focus);',
    '+  --ring-offset: 2px;',
    ' ',
    '-button:focus-visible { outline: 2px solid var(--focus-ring); }',
    '+:focus-visible { outline: var(--ring); outline-offset: var(--ring-offset); }',
  ],
  3,
  2,
);
const menu = diff(
  'web/src/lib/Menu.svelte',
  [
    '@@ -212,1 +212,1 @@',
    '-    outline: 2px solid var(--focus-ring);',
    '+    outline: var(--ring);',
  ],
  1,
  1,
);
const search = (target: string): Schema['ToolActivity'] => ({
  kind: 'search',
  target,
});
const ran = (target: string): Schema['ToolActivity'] => ({
  kind: 'run',
  target,
});
const read = (target: string): Schema['ToolActivity'] => ({
  kind: 'read',
  target,
});
const check = 'npm --prefix web run check';
const checking =
  '# check the client\nprint(await run("npm", "--prefix", "web", "run", "check").text())';

// The focus ring: a question and the work it started. Each call makes a
// turn of its own.
const ringWork = () => [
  said(
    12,
    'the focus ring is hard to see on fields. can you fix it everywhere?',
  ),
  thought(
    11,
    'the focus ring is 45% alpha; on the default light theme that is about 2.3:1, under the 3:1 a focus indicator needs. a solid accent ring is 7:1.',
    4000,
  ),
  tool(
    11,
    'files.find',
    '# find every use of the focus ring\nprint(await files.find("--focus-ring", "web/src"))',
    0.1,
    {
      activities: [search('--focus-ring')],
      output:
        'web/src/app.css:84:  --focus-ring: color-mix(…)\nweb/src/lib/Menu.svelte:212:  outline: 2px solid var(--focus-ring);',
    },
  ),
  tool(
    10,
    'files.edit',
    '# make the focus ring one solid accent\nfiles.edit("web/src/app.css", [(ring, solid), (rule, shared)])',
    0.2,
    {
      activities: [read('web/src/app.css')],
      changes: [ring],
    },
  ),
  tool(9, 'run', checking, 8.4, {
    activities: [ran(check)],
    failed: true,
    output: 'Menu.svelte:212  unknown custom property --focus-ring\n1 error',
  }),
];
const menuFix = () =>
  tool(
    8,
    'files.edit',
    '# move the menu to the shared ring\nfiles.edit("web/src/lib/Menu.svelte", old, new)',
    0.1,
    { changes: [menu] },
  );

// The composer in the dark: albedo looks, then asks before it changes anything.
const fieldWork = [
  said(5, 'the composer disappears in dark mode, can you look?'),
  thought(
    4,
    'the field and the window are close in the dark theme, so a fill alone cannot mark the edge.',
    2000,
  ),
  tool(
    4,
    'files.read',
    '# read how the composer draws its edge\nprint(files.read("web/src/lib/chat/Composer.svelte"))',
    0.1,
    {
      activities: [read('/home/ana/albedo/web/src/lib/chat/Composer.svelte')],
    },
  ),
  tool(4, 'files.read', 'print(files.read("web/src/app.css"))', 0.1, {
    activities: [read('/home/ana/albedo/web/src/app.css')],
  }),
  answered(3, 'first, one question before i touch the field styles.'),
];

const conversation = [
  said(40, 'walk me through the tokens'),
  answered(
    39,
    'three seeds make every colour. the ground, the ink and the accent go in; every role comes out, each solved to its contrast floor.',
  ),
  said(30, 'and the scales?'),
  answered(
    29,
    'space runs on a 4px rhythm with two half steps, corners go 4 to 16, and controls are 20, 24, 32 or 40 high, a step taller under a finger.',
  ),
  said(20, 'what about motion?'),
  answered(
    19,
    'three durations: 100ms for feedback, 160 for what opens and 240 for what takes the screen. what the keyboard opens many times a day opens at once.',
  ),
];

const mail: Schema['HistoryMail'] = {
  mail_id: 'mail',
  sender_session_id: 'scout',
  sender_label: 'scout',
  kind: 'result',
  external: false,
  answer: true,
};

export const histories: Record<string, HistoryEntry[]> = {
  design: [
    ...ringWork(),
    answered(9, 'one stale use in Menu.svelte; fixing it too.', 'commentary'),
    menuFix(),
    tool(7, 'run', checking, 7.9, {
      activities: [ran(check)],
      output: 'svelte-check found 0 errors',
    }),
    answered(
      7,
      'the ring was 45% alpha, about 2.3:1 on the default light theme. it is a solid accent now, 7:1, and one rule draws it for every part.',
    ),
  ],
  working: [
    ...ringWork(),
    menuFix(),
    tool(0, 'run', checking, 0, { running: true }),
  ],
  fields: fieldWork,
  lead: [
    said(7, 'do all three of these at once'),
    tool(
      6,
      'agents.start',
      '# start three sessions\nawait parallel(*(agents.start(task, name) for name, task in work))',
      0.4,
    ),
    answered(
      5,
      "all of these are going. i'll read what they find as it lands.\n\n" +
        '- [fix the macos build](session:macos-build): the linker error on darwin\n' +
        '- [review the shared canvas](session:canvas-review): what stops it landing\n' +
        '- [mark unseen text](session:unread-text): what you have not read yet',
    ),
  ],
  bubbles: [
    ...conversation,
    said(6, 'make a design system for albedo, with parts that flow together'),
    entry('user', 5, text('read all ten skills; notes are in /tmp/skills.md'), {
      turn_type: 'agent',
      mail,
    }),
  ],
};

const question = (
  id: string,
  label: string,
  words: string,
  options: [string, string][],
): Schema['QuestionItem'] => ({
  id,
  label,
  question: words,
  options: options.map(([label, description]) => ({ label, description })),
  multi: false,
  recommended: [0],
  placeholder: 'something else…',
});

/** The questions albedo is waiting on, by session. */
export const questions: Schema['QuestionSet'][] = [
  {
    id: 'set',
    session_id: 'fields',
    asker_name: 'albedo',
    target_session_id: null,
    target_name: '',
    title: 'field edges',
    blocking: false,
    status: 'open',
    questions: [
      question(
        'edges',
        'edges',
        'should every field get the edge, or only the composer?',
        [
          ['every field', 'one rule; inputs, selects and the composer match'],
          ['only the composer', 'smallest change'],
        ],
      ),
      question('when', 'when', 'and should it show before focus?', [
        ['always', 'the edge marks the field at rest'],
        ['on focus', 'quiet until you type'],
      ]),
    ],
    answers: null,
    resolved: null,
    reason: '',
    revision: 1,
    created_at: Date.parse(ago(3)),
    updated_at: Date.parse(ago(3)),
    settled_at: null,
    settled_via: '',
  },
];

const suggestion = (
  label: string,
  description: string,
  start: Partial<Schema['SuggestedStart']> = {},
): Schema['QuestionOption'] => ({
  label,
  description,
  start: {
    task: description,
    model: 'claude/claude-opus-5-5',
    effort: null,
    tier: null,
    role: '',
    cwd: '',
    worktree: true,
    state: 'ready',
    starting_at: null,
    session_id: null,
    error: '',
    note: '',
    ...start,
  },
});

questions.push({
  ...questions[0],
  id: 'suggested',
  session_id: 'suggestions',
  title: 'Suggested sessions',
  questions: [
    {
      ...questions[0].questions[0],
      id: 'start',
      label: 'Start',
      question: 'Pick any to start it in a new session.',
      multi: true,
      recommended: [],
      options: [
        suggestion(
          'Land the unread output fix',
          'two commits ahead of main, with no conflicts',
          { state: 'started', session_id: 'working' },
        ),
        suggestion(
          'Review the shared canvas',
          'about 9,700 added lines covering drawing, web pages and voice notes',
          { state: 'starting', starting_at: Date.parse(ago(0)) },
        ),
        suggestion(
          'Decide whether to keep trace exports',
          'conflicts with main in 39 files',
          {
            effort: 'high',
            cwd: '/home/ana/projects/a-folder-whose-path-runs-past-the-dock',
          },
        ),
        suggestion(
          'Land omp as an outside agent',
          'only generated files conflict',
          {
            state: 'failed',
            error: 'no folder at /home/ana/albedo-omp',
          },
        ),
        suggestion(
          'Rebuild the trace export',
          'untouched since october, and main has moved on',
          { state: 'declined', note: 'not before the release' },
        ),
      ],
    },
  ],
});

/** Messages waiting for a session's turn to end, by session. */
export const queued: Record<string, Schema['QueueItem'][]> = {
  bubbles: [
    {
      id: 'queued',
      kind: 'chat',
      source: 'chat',
      from: 'you',
      sender_session_id: null,
      delivery: 'wait',
      text: 'and keep it lowercase',
      text_truncated: false,
      editable: true,
      images: [],
      files: [],
      created_at: ago(1),
      position: 1,
      attempts: 0,
      last_error: null,
    },
  ],
};
