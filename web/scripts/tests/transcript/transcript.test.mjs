// A daemon E2E cannot see client-only grouping or whether the web client hydrates
// referenced history, or when live output yields to history its reads have not
// returned yet. Compile the real Svelte state, stubbing only its transports:
// shell outcomes must survive reload and stay outside the preceding model turn.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compile, compileModule } from 'svelte/compiler';
import { render } from 'svelte/server';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const apiURL = moduleURL(`
  export class ApiError extends Error {
    constructor(status, code, message) { super(message); this.status = status; this.code = code; }
  }
  export let page, fields, reads, batches = 0, shells = new Map(), shellReads = [], continues = [], nextId = 0, history, inputs = [], uploads = [], inputError = null;
  export function reset(items, content = {}) { page = { items, older: null }; fields = content; reads = []; batches = 0; shells = new Map(); shellReads = []; continues = []; nextId = 0; history = null; inputs = []; uploads = []; inputError = null; }
  export function failInput(error) { inputError = error; }
  export function answerHistory(read) { history = read; }
  export async function getShellCommand(session, id, signal) { shellReads.push({ id, signal }); if (!shells.has(id)) throw new Error("missing test receipt"); return shells.get(id); }
  export async function readHistory(session, at) { return history ? history(at) : page; }
  export async function readContentBatch(session, specs) {
    batches++;
    const found = new Map();
    for (const spec of specs) {
      const [id, field] = spec.split(':');
      const url = '/sessions/' + session + '/history/content?entries=' + spec;
      reads.push(url);
      const entry = fields[url] ?? fields['/sessions/' + session + '/history/content?entries=' + id];
      if (entry) {
        const merged = found.get(id) ?? {};
        if (field && field in entry) merged[field] = entry[field];
        else Object.assign(merged, entry);
        found.set(id, merged);
      }
    }
    return found;
  }
  export async function readRequests() { return { items: [], next: null }; }
  export async function readQueue() { return { items: [], total: 0, limit: 1000 }; }
  export function arrangeQueue() {}
  export function clearQueue() {}
  export function moveQueuedFirst() {}
  export function setSessionFollowActive() {}
  export function reportCompactionSettled() {}
  export async function sendContinue(session, id) { continues.push({ session, id }); }
  export async function sendMessage(session, id, text, images, files, observedAnswer) {
    inputs.push({ session, id, text, images, files, ...(observedAnswer === undefined ? {} : { observedAnswer }) });
    if (inputError) throw inputError;
  }
  export async function uploadMedia(session, id, bytes, mime) { uploads.push({ session, id, mime, bytes: [...new Uint8Array(await bytes.arrayBuffer())] }); }
  export function uuidv7() { return 'input-' + (++nextId); }
  export const held = [], released = [], edits = [], drops = [];
  let holdAnswer, editAnswer, dropError;
  export async function holdInput(session, id) { held.push({ session, id }); return holdAnswer ? holdAnswer() : { lease_ms: 30000 }; }
  export async function releaseInput(session, id) { released.push({ session, id }); }
  export async function editInput(session, id, text, images, files) { edits.push({ session, id, text, images, files }); if (editAnswer) await editAnswer(); return { input: {} }; }
  export async function dropQueued(session, id) { drops.push({ session, id }); if (dropError) throw dropError; return { items: [], total: 0, limit: 1000, page: null }; }
  export function failEdits(hold, edit, drop) {
    held.length = released.length = edits.length = drops.length = 0;
    holdAnswer = hold && (() => { throw hold; });
    editAnswer = edit && (() => { throw edit; });
    dropError = drop;
  }
  export function answerEdits(hold, edit) { holdAnswer = hold; editAnswer = edit; }
`);
const attachmentsURL = moduleURL(
  stripTypeScriptTypes(
    await readFile(
      new URL('../../../src/lib/chat/attachments.ts', import.meta.url),
      'utf8',
    ),
  ),
);
const draftsURL = moduleURL(
  stripTypeScriptTypes(
    await readFile(
      new URL('../../../src/lib/chat/drafts.ts', import.meta.url),
      'utf8',
    ),
    { mode: 'transform' },
  )
    .replace(
      "'svelte/reactivity'",
      JSON.stringify(import.meta.resolve('svelte/reactivity')),
    )
    .replace("'./attachments'", JSON.stringify(attachmentsURL)),
);
const queueEditURL = moduleURL(
  stripTypeScriptTypes(
    await readFile(
      new URL('../../../src/lib/transcript/queueEdit.ts', import.meta.url),
      'utf8',
    ),
  ),
);
const liveFrameURL = moduleURL(
  stripTypeScriptTypes(
    await readFile(
      new URL('../../../src/lib/ui/foundation/liveText.ts', import.meta.url),
      'utf8',
    ),
  ),
);
const api = await import(apiURL);
const streamURL = moduleURL(`
  let receiver;
  export function completedWatch() {}
  export function follow(session, onBatch) { receiver = onBatch; return () => { receiver = null; }; }
  export function emit(batch) { receiver?.(batch); }
`);
const stream = await import(streamURL);
const moodsURL = moduleURL(
  stripTypeScriptTypes(
    await readFile(
      new URL('../../../src/lib/transcript/moods.ts', import.meta.url),
      'utf8',
    ),
  ),
);
const burstURL = moduleURL(
  stripTypeScriptTypes(
    await readFile(
      new URL('../../../src/lib/transcript/burst.ts', import.meta.url),
      'utf8',
    ),
  ),
);
const startedURL = moduleURL(
  stripTypeScriptTypes(
    await readFile(
      new URL('../../../src/lib/transcript/agentTree.ts', import.meta.url),
      'utf8',
    ),
  ),
);
const jobNoteURL = moduleURL(
  stripTypeScriptTypes(
    await readFile(
      new URL('../../../src/lib/runtime/job-note.ts', import.meta.url),
      'utf8',
    ),
  ),
);
const imports = new Map([
  ['./api', apiURL],
  ['../api', apiURL],
  ['../api/stream', streamURL],
  [
    '../api/transport',
    import.meta.resolve('../../../src/lib/api/transport.ts'),
  ],
  ['./moods', moodsURL],
  ['./burst', burstURL],
  ['../runtime/job-note', jobNoteURL],
  ['./agentTree', startedURL],
  ['../chat/drafts', draftsURL],
  ['../chat/attachments', attachmentsURL],
  ['./queueEdit', queueEditURL],
  ['../ui/foundation/liveText', liveFrameURL],
]);
// Components the panels under test import, compiled the same way they are.
const iconsURL = moduleURL(
  stripTypeScriptTypes(
    await readFile(
      new URL('../../../src/lib/ui/foundation/icons.ts', import.meta.url),
      'utf8',
    ),
    { mode: 'transform' },
  ),
);
imports.set('./icons', iconsURL);
const iconURL = moduleURL(
  resolveImports(
    compile(
      await readFile(
        new URL('../../../src/lib/ui/foundation/Icon.svelte', import.meta.url),
        'utf8',
      ),
      { filename: 'Icon.svelte', generate: 'server' },
    ).js.code,
  ),
);
imports.set('../ui/foundation/Icon.svelte', iconURL);
function resolveImports(code) {
  return code.replace(
    /from (['"])(.*?)\1/g,
    (_, _quote, path) =>
      `from ${JSON.stringify(imports.get(path) ?? import.meta.resolve(path))}`,
  );
}
const workspaceURL = moduleURL(
  stripTypeScriptTypes(
    await readFile(
      new URL('../../../src/lib/workspace/cache.ts', import.meta.url),
      'utf8',
    ),
  ),
);
const cache = await import(workspaceURL);
imports.set('../workspace/cache', workspaceURL);
imports.set(
  '../workspace/content',
  moduleURL(
    stripTypeScriptTypes(
      await readFile(
        new URL('../../../src/lib/workspace/content.ts', import.meta.url),
        'utf8',
      ),
    ).replace("'../api'", JSON.stringify(apiURL)),
  ),
);
const source = await readFile(
  new URL('../../../src/lib/transcript/transcript.svelte.ts', import.meta.url),
  'utf8',
);
const { js } = compileModule(
  stripTypeScriptTypes(source, { mode: 'transform' }),
  {
    filename: 'transcript.svelte.js',
    generate: 'client',
  },
);
const { Transcript, displayedIn, madeIn, thumbnailSource } = await import(
  moduleURL(resolveImports(js.code))
);
const { summarize } = await import(burstURL);
const displaySource = await readFile(
  new URL('../../../src/lib/transcript/display.ts', import.meta.url),
  'utf8',
);
const displayCode = stripTypeScriptTypes(displaySource, { mode: 'transform' });
const { parseDisplay } = await import(moduleURL(resolveImports(displayCode)));

test('an artifact in a trace opens on the home of that transcript', () => {
  const machine = 'a'.repeat(64);
  const artifact = { id: 'same', version: 2 };
  const trace = { activities: [{ kind: 'artifact', target: 'new', artifact }] };
  assert.equal(madeIn(trace, 'chat')[0].id, 'same');
  assert.equal(madeIn(trace, `${machine}~chat`)[0].id, `${machine}~same`);
});

function entry(kind, position, seconds, turn = 'model-one', content = []) {
  return {
    id: `entry-${position}`,
    kind,
    position,
    turn_id: turn,
    created_at: new Date(seconds * 1000).toISOString(),
    content,
    content_complete: true,
  };
}
function message(kind, position, seconds, text, turn = 'model-one') {
  return entry(kind, position, seconds, turn, [{ kind: 'text', text }]);
}
function spokenMessage(position, seconds, text, speaker) {
  return entry('assistant', position, seconds, 'model-one', [
    { kind: 'text', text },
    { kind: 'json', field: 'speaker', value: speaker },
  ]);
}
function shell(position, seconds, id = `shell-${position}`) {
  return entry('shell_command', position, seconds, null, [
    {
      kind: 'json',
      field: 'shell_command',
      value: {
        id,
        command: 'echo hello',
        status: 'completed',
        exit_code: 0,
        output: 'hello\n',
        output_bytes: 6,
        truncated: false,
        error: null,
        history_seq: position,
      },
    },
  ]);
}
const conversation = () => [
  message('user', 1, 1, 'hello'),
  message('assistant', 2, 2, 'ready'),
];

test('retry keeps file bytes, upload and input identity; cancellation hands both attachment kinds back to the draft', async () => {
  api.reset([]);
  api.failInput(new Error('offline'));
  const transcript = new Transcript('session');
  const image = {
    mime_type: 'image/png',
    data: 'AA==',
    preview: 'data:image/png;base64,AA==',
  };
  const file = { name: 'binary.dat', data: 'AP8=', size: 2 };
  const text = 'inspect [Image #1], as in [File #1: example.txt]';
  await transcript.send(text, [image], [file]);
  assert.match(transcript.pending[0].error, /offline/);
  const pending = transcript.blocks.find((block) => block.kind === 'user');
  assert.equal(pending.text, text, 'typed words are shown as typed');
  assert.deepEqual(
    pending.files.map(({ name, size }) => ({ name, size })),
    [{ name: 'binary.dat', size: 2 }],
  );
  assert.equal(pending.images.length, 1);
  const id = transcript.pending[0].id;
  api.failInput(null);
  await transcript.retry(id);
  assert.deepEqual(api.inputs[0], api.inputs[1]);
  const [{ upload }] = api.inputs[1].images;
  assert.deepEqual(api.inputs[1], {
    session: 'session',
    id,
    text,
    images: [{ upload }],
    files: [{ name: 'binary.dat', data: 'AP8=' }],
  });
  const sent = {
    session: 'session',
    id: upload,
    mime: 'image/png',
    bytes: [0],
  };
  assert.deepEqual(api.uploads, [sent, sent]);
  assert.deepEqual(
    transcript
      .take([id])
      .map(({ text, images, files }) => ({ text, images, files })),
    [{ text, images: [image], files: [file] }],
  );
  assert.equal(transcript.pending.length, 0);
});

test('a quick reply keeps its precondition on retry and drops a stale rejection', async () => {
  api.reset([]);
  api.failInput(new Error('offline'));
  const transcript = new Transcript('session', () => false);
  await transcript.send('yes', [], [], 'answer-1');

  assert.equal(api.inputs[0].observedAnswer, 'answer-1');
  api.failInput(
    new api.ApiError(409, 'observed_answer_changed', 'chat changed'),
  );
  await transcript.retry(api.inputs[0].id);

  assert.deepEqual(api.inputs[1], api.inputs[0]);
  assert.deepEqual(transcript.pending, []);
  assert.match(transcript.quickReplyFeedback, /chat changed/);
});

test('history shows file cards only from entry metadata and keeps label-like words', async () => {
  const literal = message('user', 1, 1, 'Explain [File #1: example.txt]');
  const attached = {
    ...message('user', 2, 2, 'inspect [Image #1]'),
    files: [{ name: 'report.pdf', size: 12 }],
  };
  attached.content.push({
    kind: 'image',
    image: { mime_type: 'image/png', reference: { url: '/image-one' } },
  });
  api.reset([literal, attached]);
  const transcript = new Transcript('session');
  await transcript.load();
  const [first, second] = transcript.blocks.filter(
    (block) => block.kind === 'user',
  );
  assert.equal(first.text, 'Explain [File #1: example.txt]');
  assert.deepEqual(first.files, []);
  assert.equal(second.text, 'inspect [Image #1]');
  assert.deepEqual(second.files, [{ name: 'report.pdf', size: 12 }]);
  assert.deepEqual(second.images, [
    {
      src: '/api/image-one',
      width: undefined,
      height: undefined,
      mime: 'image/png',
    },
  ]);
});

test('a dot with generic files is a message, while a bare dot still continues', async () => {
  api.reset([]);
  const transcript = new Transcript('session');
  const file = { name: 'LICENSE', data: '', size: 0 };
  await transcript.send('.', [], [file]);
  assert.equal(api.inputs.length, 1);
  assert.deepEqual(api.inputs[0].files, [{ name: 'LICENSE', data: '' }]);
  assert.equal(api.continues.length, 0);
  await transcript.send('.');
  assert.equal(api.continues.length, 1);
});

test('idle shell commands follow one model sign-off without extending its duration', () => {
  const transcript = new Transcript('session');
  transcript.entries = [
    ...conversation(),
    shell(3, 120),
    shell(4, 180),
    message('user', 5, 240, 'next', 'model-two'),
    message('assistant', 6, 241, 'again', 'model-two'),
  ];
  assert.deepEqual(
    transcript.blocks.map((b) => b.kind),
    ['user', 'assistant', 'end', 'shell', 'shell', 'user', 'assistant', 'end'],
  );
  const ends = transcript.blocks.filter((b) => b.kind === 'end');
  assert.deepEqual(
    ends.map((b) => b.elapsedMs),
    [1000, 1000],
  );
  assert.equal(ends[0].text, 'ready');
});

test('collapsed traces fold prose once work follows it, and keep the newest prose out while it streams', () => {
  const transcript = new Transcript('session', () => true);
  const steps = [
    message('user', 1, 1, 'hello'),
    message('assistant', 2, 2, 'looking'),
    message('thinking', 3, 3, 'hmm'),
    message('assistant', 4, 4, 'done'),
  ];
  transcript.entries = steps;
  transcript.running = true;
  assert.deepEqual(
    transcript.groups.map((g) => g.kind),
    ['user', 'work', 'assistant'],
  );
  assert.deepEqual(
    transcript.groups[1].steps.map((s) => s.text),
    ['looking', 'hmm'],
  );
  transcript.entries = [...steps, message('thinking', 5, 5, 'more')];
  assert.deepEqual(
    transcript.groups.map((g) => g.kind),
    ['user', 'work'],
  );
  assert.deepEqual(
    transcript.groups[1].steps.map((s) => s.text),
    ['looking', 'hmm', 'done', 'more'],
  );
  transcript.entries = steps;
  transcript.running = false;
  assert.deepEqual(
    transcript.groups.map((g) => g.kind),
    ['user', 'work', 'assistant', 'end'],
  );
  assert.equal(transcript.groups[2].text, 'done');
});

test('an unowned idle note does not extend the preceding turn duration', () => {
  const transcript = new Transcript('session');
  transcript.entries = [
    message('user', 1, 1, 'hello', 'model-one'),
    message('assistant', 2, 2, 'answer', 'model-one'),
    message('note', 3, 1000, 'Persona changed', null),
    message('user', 4, 2000, 'next', 'model-two'),
  ];

  const end = transcript.blocks.find((block) => block.kind === 'end');
  assert.equal(end.elapsedMs, 1000);
  assert.ok(
    transcript.blocks.some(
      (block) => block.kind === 'note' && block.text === 'Persona changed',
    ),
  );
});

test('history assistant labels retain the persona snapshot that spoke', () => {
  const transcript = new Transcript('session');
  transcript.entries = [
    message('user', 1, 1, 'hello'),
    spokenMessage(2, 2, 'first answer', 'old persona'),
    message('assistant', 3, 3, 'ordinary answer'),
    message('user', 4, 4, 'again'),
    spokenMessage(5, 5, 'second answer', 'new persona'),
  ];

  assert.deepEqual(
    transcript.blocks
      .filter((block) => block.kind === 'assistant')
      .map((block) => block.speaker),
    ['old persona', 'albedo', 'new persona'],
  );
});

test('collapsed traces follow the daemon labels over position', () => {
  const transcript = new Transcript('session', () => true);
  const labelled = (position, text, phase) => ({
    ...message('assistant', position, position, text),
    phase,
  });
  transcript.entries = [
    message('user', 1, 1, 'hello'),
    labelled(2, 'early answer', 'final'),
    message('thinking', 3, 3, 'hmm'),
    labelled(4, 'one more look', 'commentary'),
  ];
  assert.deepEqual(
    transcript.groups.map((g) => g.kind),
    ['user', 'assistant', 'work', 'end'],
  );
  assert.equal(transcript.groups[1].text, 'early answer');
  assert.deepEqual(
    transcript.groups[2].steps.map((s) => s.text),
    ['hmm', 'one more look'],
  );
});

test('collapsed traces keep the last words of a turn that ended without a final row', () => {
  const transcript = new Transcript('session', () => true);
  const labelled = (position, text, phase) => ({
    ...message('assistant', position, position, text),
    phase,
  });
  const ran = {
    ...entry('tool', 4, 4),
    tool: { tool_call_id: 'call', name: 'python', status: 'completed' },
  };
  transcript.entries = [
    message('user', 1, 1, 'hello'),
    labelled(2, 'having a look', 'commentary'),
    message('thinking', 3, 3, 'hmm'),
    labelled(4, 'waiting on the build; it will wake me', 'commentary'),
    ran,
  ];
  transcript.running = true;
  assert.deepEqual(
    transcript.groups.map((g) => g.kind),
    ['user', 'work'],
  );
  transcript.running = false;
  assert.deepEqual(
    transcript.groups.map((g) => g.kind),
    ['user', 'work', 'assistant', 'work', 'end'],
  );
  assert.equal(
    transcript.groups[2].text,
    'waiting on the build; it will wake me',
  );
  assert.deepEqual(
    transcript.groups[1].steps.map((s) => s.text),
    ['having a look', 'hmm'],
  );
});

test('a turn signs off below its answer once the live text commits', () => {
  const transcript = new Transcript('session');
  const ran = {
    ...entry('tool', 2, 3),
    tool: { tool_call_id: 'call', name: 'python', status: 'completed' },
  };
  transcript.entries = [message('user', 1, 1, 'hello'), ran];
  transcript.live = [{ id: 'm', kind: 'text', text: 'the answer' }];
  assert.deepEqual(
    transcript.blocks.map((b) => b.kind),
    ['user', 'tool', 'assistant'],
  );
  transcript.entries = [
    ...transcript.entries,
    message('assistant', 3, 5, 'the answer'),
  ];
  transcript.live = [];
  assert.deepEqual(
    transcript.blocks.map((b) => b.kind),
    ['user', 'tool', 'assistant', 'end'],
  );
  assert.equal(transcript.blocks.at(-1).elapsedMs, 4000);
});

test('a concurrent transient shell does not sign off an active model turn', () => {
  const transcript = new Transcript('session');
  transcript.entries = conversation();
  transcript.running = true;
  transcript.trackShell(shell(3, 120).content[0].value);
  assert.deepEqual(
    transcript.blocks.map((b) => b.kind),
    ['user', 'assistant', 'shell'],
  );
  transcript.running = false;
  assert.deepEqual(
    transcript.blocks.map((b) => b.kind),
    ['user', 'assistant', 'end', 'shell'],
  );
});

test('referenced shell receipts hydrate on load without fetching unrelated tool output', async () => {
  const receipt = shell(3, 120);
  receipt.content[0].value.output = 'x'.repeat(64 * 1024);
  receipt.content[0].value.output_bytes = 128 * 1024;
  const url = '/sessions/session/history/content?entries=3:shell_command';
  const toolURL = '/sessions/session/history/content?entries=4:result';
  const referenced = {
    ...receipt,
    content_complete: false,
    content: [
      {
        kind: 'reference',
        reference: { url, field: 'shell_command', bytes: 65000 },
      },
    ],
  };
  const tool = {
    ...entry('tool', 4, 121, null),
    tool: { tool_call_id: 'call-4', name: 'python', status: 'completed' },
    content_complete: false,
    content: [
      {
        kind: 'reference',
        reference: { url: toolURL, field: 'result', bytes: 1000000 },
      },
    ],
  };
  api.reset([...conversation(), referenced, tool], {
    [url]: { shell_command: JSON.stringify(receipt.content[0].value) },
  });
  const transcript = new Transcript('session');
  await transcript.load();
  assert.equal(transcript.error, null);
  assert.deepEqual(api.reads, [url]);
  assert.equal(
    transcript.blocks.find((b) => b.kind === 'shell')?.command.command,
    'echo hello',
  );
  assert.equal(
    transcript.entries.find((e) => e.id === receipt.id).content_complete,
    true,
  );
});

test("a page's referenced messages load in one batch read", async () => {
  const long = (position) => ({
    ...message('assistant', position, position, ''),
    content_complete: false,
    content: [
      {
        kind: 'reference',
        reference: {
          url: `/sessions/session/history/content?entries=${position}:text`,
          field: 'text',
          bytes: 70000,
        },
      },
    ],
  });
  api.reset([message('user', 1, 1, 'hello'), long(2), long(3)], {
    '/sessions/session/history/content?entries=2:text': { text: 'first' },
    '/sessions/session/history/content?entries=3:text': { text: 'second' },
  });
  const transcript = new Transcript('session');
  await transcript.load();
  assert.equal(api.batches, 1);
  assert.deepEqual(
    transcript.blocks.filter((b) => b.kind === 'assistant').map((b) => b.text),
    ['first', 'second'],
  );
});

test('rows that did not change keep their objects when a page arrives or text streams in', () => {
  const transcript = new Transcript('session');
  transcript.entries = conversation();
  transcript.running = true;
  const before = transcript.groups;
  // Equal entries as new objects, as a poll or an expansion hands over.
  transcript.entries = [
    ...conversation(),
    message('user', 3, 3, 'more', 'model-two'),
  ];
  transcript.live = [{ id: 'live-1', kind: 'text', text: 'stream' }];
  const after = transcript.groups;
  assert.deepEqual(
    after.map((group) => group.kind),
    ['user', 'assistant', 'end', 'user', 'assistant'],
  );
  before.forEach((group, index) => assert.equal(after[index], group));
});

test('a mid-turn committed receipt does not split the turn or duplicate its sign-off', () => {
  const transcript = new Transcript('session');
  const receipt = { ...shell(3, 4), turn_id: 'model-one' };
  transcript.entries = [
    ...conversation(),
    receipt,
    message('assistant', 4, 9, 'used the shell result'),
  ];
  assert.deepEqual(
    transcript.blocks.map((b) => b.kind),
    ['user', 'assistant', 'shell', 'assistant', 'end'],
  );
  const [end] = transcript.blocks.filter((b) => b.kind === 'end');
  assert.equal(end.elapsedMs, 8000);
  assert.equal(end.text, 'used the shell result');
});

test('delivery events overlay stale history without losing preview or accepting a late admission downgrade', () => {
  const transcript = new Transcript('session');
  const receipt = shell(3, 4);
  const command = {
    ...receipt.content[0].value,
    delivery: 'pending',
    output: 'a richer history preview\n',
  };
  receipt.content[0].value = command;
  transcript.entries = [...conversation(), receipt];
  transcript.attach();
  try {
    assert.equal(
      transcript.blocks.find((b) => b.kind === 'shell').command.delivery,
      'pending',
    );
    stream.emit({
      events: [
        {
          type: 'shell_command',
          data: {
            shell_command: { ...command, delivery: 'delivered', output: 'a' },
          },
        },
      ],
    });
    transcript.trackShell({
      ...command,
      status: 'running',
      exit_code: null,
      history_seq: null,
      delivery: 'pending',
      output: '',
    });
    const blocks = transcript.blocks.filter((b) => b.kind === 'shell');
    assert.equal(blocks.length, 1);
    assert.equal(blocks[0].command.delivery, 'delivered');
    assert.equal(blocks[0].command.status, 'completed');
    assert.equal(blocks[0].command.output, command.output);
    assert.equal(blocks[0].command.history_seq, 3);
  } finally {
    transcript.detach();
  }
});

test('the queue shows the block reason on open and clears it on recovery', async () => {
  const filename = 'QueuePanel.svelte';
  const source = await readFile(
    new URL(`../../../src/lib/chat/${filename}`, import.meta.url),
    'utf8',
  );
  const { js } = compile(source, { filename, generate: 'server' });
  const { default: QueuePanel } = await import(
    moduleURL(resolveImports(js.code))
  );
  api.reset([]);
  const transcript = new Transcript('session');
  const detail = 'provider disabled';
  const status = {
    phase: 'idle',
    blocking_reason: { code: 'inputs_blocked', detail },
  };
  const visible = () =>
    render(QueuePanel, {
      props: { sessionId: 'session', transcript },
    }).body.includes(detail);
  transcript.attach();
  try {
    stream.emit({ kind: 'reset', snapshot: { status }, events: [] });
    assert.equal(visible(), true);
    stream.emit({
      events: [
        { type: 'status', data: { phase: 'preparing', blocking_reason: null } },
      ],
    });
    assert.equal(visible(), false);
    stream.emit({ events: [{ type: 'status', data: status }] });
    assert.equal(visible(), true);
  } finally {
    transcript.detach();
  }
});

test('reset refreshes an older pending history receipt whose ACK was missed offline', async () => {
  const receipt = shell(3, 4);
  receipt.content[0].value.delivery = 'pending';
  api.reset([receipt]);
  api.shells.set('shell-3', {
    ...receipt.content[0].value,
    delivery: 'delivered',
  });
  const transcript = new Transcript('session');
  transcript.entries = [receipt];
  transcript.attach();
  try {
    stream.emit({
      kind: 'reset',
      events: [],
      snapshot: { shell_commands: [] },
    });
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(transcript.blocks[0].command.delivery, 'delivered');
    assert.equal(
      transcript.blocks[0].command.output,
      receipt.content[0].value.output,
    );
    assert.deepEqual(
      api.shellReads.map((read) => read.id),
      ['shell-3'],
    );
  } finally {
    transcript.detach();
  }
});

test('initial hydration finishing after reset still refreshes a pending receipt', async () => {
  const receipt = shell(3, 4);
  receipt.content[0].value.delivery = 'pending';
  api.reset([receipt]);
  api.shells.set('shell-3', {
    ...receipt.content[0].value,
    delivery: 'delivered',
  });
  const transcript = new Transcript('session');
  const loading = transcript.load();
  transcript.attach();
  try {
    stream.emit({
      kind: 'reset',
      events: [],
      snapshot: { shell_commands: [] },
    });
    await loading;
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(transcript.blocks[0].command.delivery, 'delivered');
    assert.deepEqual(
      api.shellReads.map((read) => read.id),
      ['shell-3'],
    );
  } finally {
    transcript.detach();
  }
});

test('reset restores delivery over older canonical metadata and legacy rows stay unknown', () => {
  const transcript = new Transcript('session');
  const receipt = shell(3, 4);
  transcript.entries = [receipt];
  assert.equal(transcript.blocks[0].command.delivery, 'unknown');
  transcript.attach();
  try {
    for (const delivery of ['pending', 'delivered']) {
      stream.emit({
        kind: 'reset',
        events: [],
        snapshot: {
          shell_commands: [{ ...receipt.content[0].value, delivery }],
        },
      });
      assert.equal(transcript.blocks[0].command.delivery, delivery);
      assert.equal(
        transcript.blocks.filter((b) => b.kind === 'shell').length,
        1,
      );
    }
  } finally {
    transcript.detach();
  }
});

test('sending a lone dot submits a continue input without adding a user bubble or restoring on cancel', async () => {
  api.reset([]);
  const transcript = new Transcript('session');
  transcript.entries = conversation();
  await transcript.send('.');
  assert.deepEqual(api.continues, [{ session: 'session', id: 'input-1' }]);
  assert.deepEqual(
    transcript.blocks.map((b) => b.kind),
    ['user', 'assistant', 'end'],
  );
  assert.deepEqual(transcript.take(['input-1']), []);
  assert.equal(transcript.pending.length, 0);
});

const flush = () => new Promise((resolve) => setImmediate(resolve));

/** History reads that answer only when the test says so, in the order they were asked. */
function heldReads() {
  const asked = [];
  let seen = 0;
  api.answerHistory(
    (at) =>
      new Promise((resolve, reject) => asked.push({ at, resolve, reject })),
  );
  asked.next = async () => {
    if (seen < asked.length) return asked[seen++];
    await flush();
    assert.ok(seen < asked.length, 'expected a history read');
    return asked[seen++];
  };
  return asked;
}
const liveIds = (transcript) => transcript.live.map((item) => item.id);

test('opted-in live text measures one frame opportunity and counts lost rows locally', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const name = 'albedo.liveFrames';
  const entries = () => performance.getEntriesByName(name);
  const frames = new Set();
  function advance() {
    const [frame] = frames;
    frames.delete(frame);
    frame();
  }
  let now = 0;
  let option = 'true';
  const document = new EventTarget();
  globalThis.window = {
    document,
    localStorage: {
      getItem: (key) => (key === 'albedo.debug.liveFrames' ? option : null),
    },
    performance: {
      now: () => now,
      clearMeasures: performance.clearMeasures.bind(performance),
      measure: performance.measure.bind(performance),
    },
    requestAnimationFrame(fn) {
      frames.add(fn);
      return fn;
    },
    cancelAnimationFrame: (fn) => frames.delete(fn),
  };
  t.after(() => {
    delete globalThis.window;
    performance.clearMeasures(name);
  });
  // Reimport as on a page reload, preserving the stream and API fixtures.
  async function open() {
    const code = resolveImports(js.code).replace(
      liveFrameURL,
      `${liveFrameURL}#${option}`,
    );
    const { Transcript } = await import(moduleURL(code));
    const transcript = new Transcript('private-session');
    transcript.attach();
    return transcript;
  }
  function emit(message_id, text, type = 'text') {
    stream.emit({ events: [{ type, data: { message_id, text } }] });
  }
  const disabled = await open();
  emit('off', 'secret');
  assert.equal(disabled.groups.at(-1).frame, undefined);
  disabled.detach();
  option = '1';
  const transcript = await open();
  t.after(() => transcript.detach());
  transcript.frameEligible = () => false;
  emit('parked', 'inert window');
  assert.equal(transcript.groups.at(-1).frame, undefined);
  transcript.frameEligible = () => true;
  emit('thought', 'private', 'thinking');
  emit('first', '');
  now = 10;
  emit('first', 'answer');
  now = 20;
  emit('first', ' continued');
  assert.equal(frames.size, 0);
  const unmount = transcript.groups.at(-1).frame.rendered();
  advance();
  assert.equal(entries().length, 0);
  now = 40;
  advance();
  unmount();
  assert.deepEqual(entries()[0].detail, {
    samples: 1,
    lost: 0,
    sumMs: 30,
    maxMs: 30,
    lastMs: 30,
  });

  emit('replaced', 'superseded');
  emit('hidden', 'answer');
  transcript.groups.at(-1).frame.rendered();
  advance();
  document.hidden = true;
  document.dispatchEvent(new Event('visibilitychange'));
  assert.equal(frames.size, 0);
  document.hidden = false;
  emit('folded', 'not mounted');
  t.mock.timers.tick(5000);
  emit('detached', 'answer');
  transcript.groups.at(-1).frame.rendered();
  transcript.detach();
  assert.equal(frames.size, 0);
  assert.equal(entries().length, 1);
  assert.deepEqual(entries()[0].detail, {
    samples: 1,
    lost: 4,
    sumMs: 30,
    maxMs: 30,
    lastMs: 30,
  });
});

test('a reply committed while an earlier read is in flight stays live until a later read brings its entry', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  api.reset([]);
  const asked = heldReads();
  const transcript = new Transcript('session');
  transcript.entries = conversation();
  transcript.attach();
  try {
    stream.emit({
      events: [
        { type: 'text', data: { message_id: 'm1', text: 'first' } },
        {
          type: 'committed',
          data: { high_water: 3, replaces_live_ids: ['m1'] },
        },
      ],
    });
    t.mock.timers.tick(60);
    const first = await asked.next();
    assert.equal(asked.length, 1);
    stream.emit({
      events: [
        { type: 'text', data: { message_id: 'm2', text: 'second' } },
        {
          type: 'committed',
          data: { high_water: 4, replaces_live_ids: ['m2'] },
        },
      ],
    });
    t.mock.timers.tick(60);
    await flush();
    assert.equal(asked.length, 1);
    assert.deepEqual(liveIds(transcript), ['m1', 'm2']);

    // The first read went out before m2 committed, so its answer lacks m2.
    first.resolve({
      items: [message('assistant', 3, 3, 'first')],
      newer: null,
    });
    const second = await asked.next();
    assert.deepEqual(liveIds(transcript), ['m2']);
    assert.equal(
      asked.length,
      2,
      'the shared poll reads again for the commit that came during it',
    );
    assert.deepEqual(second.at, { after: 3 });

    second.resolve({
      items: [message('assistant', 4, 4, 'second')],
      newer: null,
    });
    await flush();
    assert.deepEqual(liveIds(transcript), []);
    assert.deepEqual(
      transcript.entries.map((e) => e.position),
      [1, 2, 3, 4],
    );
  } finally {
    transcript.detach();
  }
});

test('a failed history read keeps the committed reply live, even once the session rests', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  api.reset([]);
  const asked = heldReads();
  const transcript = new Transcript('session');
  transcript.entries = conversation();
  transcript.attach();
  try {
    stream.emit({
      events: [
        {
          type: 'tool_progress',
          data: { progress: { call_id: 'pending-tool', name: 'python' } },
        },
        { type: 'text', data: { message_id: 'm1', text: 'answer' } },
        { type: 'committed', data: { replaces_all_live: true } },
        { type: 'status', data: { phase: 'idle' } },
      ],
    });
    t.mock.timers.tick(60);
    const first = await asked.next();
    first.reject(new Error('daemon unreachable'));
    await flush();
    assert.deepEqual(liveIds(transcript), ['m1']);
    assert.deepEqual(transcript.progress, []);

    // The next poll that succeeds is what retires it.
    const poll = transcript.poll();
    const second = await asked.next();
    second.resolve({
      items: [message('assistant', 3, 3, 'answer')],
      newer: null,
    });
    await poll;
    assert.deepEqual(liveIds(transcript), []);
    assert.deepEqual(transcript.progress, []);
  } finally {
    transcript.detach();
  }
});

test('display activities surface on live poll, summarize in bursts, and parse markdown, code, and diff modes', async () => {
  const trace = {
    activities: [
      {
        kind: 'display',
        target: 'design notes',
        detail: '**design notes**\nsummary\n\n### Architecture\n- item',
      },
      {
        kind: 'display',
        target: 'main.go',
        detail: '**main.go**\n\npackage main\nfunc main() {}',
      },
      {
        kind: 'display',
        target: 'patch',
        detail:
          '**patch**\nupdated exports\n\n--- a/src/app.ts\n+++ b/src/app.ts\n@@ -1 +1 @@\n-const x = 1;\n+const x = 2;',
      },
    ],
    changes: [],
    truncated: false,
  };
  assert.equal(
    summarize([{ kind: 'tool', name: 'python', trace }], '').text,
    'displayed “design notes”, “main.go”, “patch”',
  );
  assert.deepEqual(
    displayedIn('entry-2', trace).map((item) => [
      item.entryId,
      item.index,
      item.title,
    ]),
    [
      ['entry-2', 0, 'design notes'],
      ['entry-2', 1, 'main.go'],
      ['entry-2', 2, 'patch'],
    ],
  );
  assert.deepEqual(parseDisplay('design notes', trace.activities[0].detail), {
    header: 'summary',
    body: '### Architecture\n- item',
    natural: 'markdown',
    fileName: 'design notes',
    files: [],
  });
  assert.deepEqual(parseDisplay('main.go', trace.activities[1].detail), {
    header: '',
    body: 'package main\nfunc main() {}',
    natural: 'code',
    fileName: 'main.go',
    files: [],
  });
  assert.deepEqual(parseDisplay('patch', trace.activities[2].detail), {
    header: 'updated exports',
    body: '--- a/src/app.ts\n+++ b/src/app.ts\n@@ -1 +1 @@\n-const x = 1;\n+const x = 2;',
    natural: 'diff',
    fileName: 'src/app.ts',
    files: [
      {
        path: 'src/app.ts',
        diff: '--- a/src/app.ts\n+++ b/src/app.ts\n@@ -1 +1 @@\n-const x = 1;\n+const x = 2;',
        added: 1,
        removed: 1,
      },
    ],
  });

  const tool = {
    ...entry('tool', 3, 3, 'model-one', [
      {
        kind: 'reference',
        reference: {
          url: '/sessions/session/history/content?entries=3:trace',
          field: 'trace',
          bytes: 500,
        },
      },
    ]),
    content_complete: false,
    tool: { tool_call_id: 'call-1', name: 'python', status: 'completed' },
  };
  api.reset(conversation(), {
    '/sessions/session/history/content?entries=3:trace': {
      trace: JSON.stringify(trace),
    },
  });
  const transcript = new Transcript('session');
  await transcript.load();
  assert.deepEqual(transcript.displayed, []);
  api.answerHistory(() => Promise.resolve({ items: [tool], newer: null }));
  await transcript.poll();
  assert.equal(transcript.displayed.length, 3);
  assert.equal(transcript.displayed[0].title, 'design notes');
});

const { draftOf } = await import(draftsURL);
const queued = (id) => ({
  items: [{ id, text: '' }],
  total: 1,
  limit: 1000,
  page: null,
});

async function queuedSend(text, session = 'session') {
  const transcript = new Transcript(session);
  await transcript.load();
  await transcript.send(text);
  const [{ id }] = transcript.pending;
  transcript.applyQueue(queued(id));
  const draft = draftOf(session);
  Object.assign(draft, { text: '', notice: '' });
  return { transcript, id, draft };
}

test('editing a queued message holds it, loads it, and saves it in place', async () => {
  api.reset([]);
  api.failEdits(null, null, null);
  const { transcript, id, draft } = await queuedSend('fix the parser');
  draft.text = 'half typed';
  await transcript.beginEdit(id);
  assert.deepEqual(api.held, [{ session: 'session', id }]);
  assert.equal(transcript.editing.id, id);
  assert.equal(transcript.editing.draft.text, 'fix the parser');
  assert.equal(draft.text, 'half typed');
  await transcript.saveEdit('fix the lexer', [], []);
  assert.deepEqual(api.edits.at(-1), {
    session: 'session',
    id,
    text: 'fix the lexer',
    images: [],
    files: [],
  });
  assert.equal(transcript.editing, null);
  assert.equal(draft.text, 'half typed', 'the stashed draft comes back');
  assert.equal(transcript.pending[0].text, 'fix the lexer');
});

test('submitting an empty edit cancels the queued message', async () => {
  api.reset([]);
  api.failEdits(null, null, null);
  const { transcript, id, draft } = await queuedSend('drop me');
  await transcript.beginEdit(id);
  await transcript.saveEdit('', [], []);
  assert.deepEqual(api.drops, [{ session: 'session', id }]);
  assert.equal(transcript.pending.length, 0);
  assert.equal(transcript.editing, null);
  assert.equal(draft.text, '');
});

test('a hold the agent already refused changes nothing and says so', async () => {
  api.reset([]);
  api.failEdits(
    Object.assign(new Error('read'), { code: 'input_not_waiting' }),
    null,
    null,
  );
  const { transcript, id, draft } = await queuedSend('too late');
  await transcript.beginEdit(id);
  assert.equal(transcript.editing, null);
  assert.equal(draft.text, '');
  assert.match(draft.notice, /already read/);
});

test('an edit refused as already read keeps what was typed as a draft', async () => {
  api.reset([]);
  api.failEdits(
    null,
    Object.assign(new Error('read'), { code: 'input_not_waiting' }),
    null,
  );
  const { transcript, id, draft } = await queuedSend('original');
  await transcript.beginEdit(id);
  await transcript.saveEdit('my correction', [], []);
  assert.equal(transcript.editing, null);
  assert.match(draft.text, /my correction/);
  assert.match(draft.notice, /no longer waiting/);
});

test('a pending hold admits only one edit and releases a late hold after detach', async () => {
  api.reset([]);
  api.failEdits(null, null, null);
  const original = await queuedSend('original', 'source');
  const other = await queuedSend('unrelated', 'destination');
  const hold = Promise.withResolvers();
  api.answerEdits(() => hold.promise, null);
  const opening = original.transcript.beginEdit(original.id);
  void original.transcript.beginEdit(original.id);
  original.draft.text = 'typed while waiting';
  other.draft.text = 'other session';
  original.transcript.detach();
  hold.resolve({ lease_ms: 30000 });
  await opening;
  assert.deepEqual(api.held, [{ session: 'source', id: original.id }]);
  assert.deepEqual(api.released, [{ session: 'source', id: original.id }]);
  assert.equal(original.transcript.editing, null);
  assert.equal(original.draft.text, 'typed while waiting');
  assert.equal(other.draft.text, 'other session');
});

test('a late save failure restores the edit to its own session after detach', async () => {
  api.reset([]);
  api.failEdits(null, null, null);
  const { transcript, id, draft } = await queuedSend('original', 'source');
  draft.text = 'ordinary draft';
  await transcript.beginEdit(id);
  const answer = Promise.withResolvers();
  api.answerEdits(null, () => answer.promise);
  const saving = transcript.saveEdit('correction', [], []);
  void transcript.saveEdit('duplicate', [], []);
  transcript.cancelEdit();
  transcript.detach();
  draft.text = 'continued in a reopened source chat';
  answer.reject(new Error('connection lost'));
  await saving;
  assert.deepEqual(
    api.edits.map(({ session, text }) => [session, text]),
    [['source', 'correction']],
  );
  assert.equal(draft.text, 'continued in a reopened source chat\n\ncorrection');
  assert.match(draft.notice, /connection lost/);
  assert.equal(transcript.editing, null);
});

test('save waits for an in-flight renewal of the same input', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  api.reset([]);
  api.failEdits(null, null, null);
  const { transcript, id, draft } = await queuedSend('original', 'renewing');
  draft.text = 'ordinary';
  const renewal = Promise.withResolvers();
  api.answerEdits(
    () => (api.held.length === 1 ? { lease_ms: 3000 } : renewal.promise),
    null,
  );
  await transcript.beginEdit(id);
  transcript.editing.draft.text = 'corrected';
  t.mock.timers.tick(1000);
  const saving = transcript.saveEdit('corrected', [], []);
  await Promise.resolve();
  assert.equal(transcript.editPending, 'saving');
  assert.equal(transcript.editing.draft.text, 'corrected');
  assert.equal(api.edits.length, 0);
  renewal.resolve({ lease_ms: 3000 });
  await saving;
  t.mock.timers.tick(10000);
  assert.equal(api.held.length, 2);
  assert.equal(api.edits.length, 1);
  assert.equal(transcript.editPending, null);
  assert.equal(draft.text, 'ordinary');
});

test('user blocks keep mail sender metadata and do not carry user read receipts', async () => {
  api.reset([
    {
      ...message('user', 1, 1, 'hello', 't1'),
      turn_type: 'user',
    },
    message('assistant', 2, 2, 'on it', 't1'),
    {
      ...message('user', 3, 3, 'finished the check', 't2'),
      turn_type: 'agent',
      mail: {
        mail_id: 'mail-1',
        sender_session_id: 'child-1',
        sender_label: 'Scout',
        kind: 'result',
        external: false,
        answer: true,
      },
    },
  ]);
  const transcript = new Transcript('session');
  await transcript.load();
  const [human, agent] = transcript.blocks.filter((b) => b.kind === 'user');
  assert.equal(human.from, null);
  assert.equal(human.mail, null);
  assert.equal(human.turnType, 'user');
  assert.equal(agent.from, 'scout');
  assert.deepEqual(agent.mail, {
    senderId: 'child-1',
    external: false,
    answer: true,
  });
  assert.equal(agent.turnType, 'agent');
  assert.equal(transcript.receipt, null);
});

test('chat can reveal and hide automatic Honcho recall from history and the live stream', async () => {
  const recalled = entry('note', 3, 3, 'model-one', [
    {
      kind: 'text',
      field: 'text',
      text: '## Explicit Observations\nremembered preferences',
    },
    { kind: 'json', field: 'origin', value: 'honcho' },
  ]);
  api.reset([...conversation(), recalled]);
  const transcript = new Transcript('session');
  await transcript.load();
  transcript.attach();
  stream.emit({
    generation: 'g1',
    cursor: 1,
    events: [
      {
        type: 'note',
        sequence: 1,
        data: {
          entry_id: 'live-recall',
          origin: 'honcho',
          text: 'more preferences',
        },
      },
    ],
  });
  assert.deepEqual(
    transcript.blocks.map((b) => b.kind),
    ['user', 'assistant', 'end'],
  );
  transcript.showHonchoRecall = true;
  const notes = () =>
    transcript.blocks.filter((block) => block.kind === 'note');
  assert.deepEqual(
    notes().map((note) => note.text),
    ['remembered preferences', 'more preferences'],
  );
  assert.ok(notes().every((note) => note.title === 'Honcho observations'));
  transcript.showHonchoRecall = false;
  assert.deepEqual(notes(), []);
  transcript.detach();
});

test('live stream notes render in place and ignore agent progress', async () => {
  api.reset(conversation());
  const transcript = new Transcript('session');
  await transcript.load();
  transcript.attach();
  stream.emit({
    generation: 'g1',
    cursor: 1,
    events: [
      {
        type: 'note',
        sequence: 1,
        data: { origin: 'agent', text: 'checking files' },
      },
      {
        type: 'note',
        sequence: 2,
        data: {
          origin: 'daemon',
          text: 'python kernel reattached; its variables and jobs carried on',
        },
      },
    ],
  });
  assert.deepEqual(
    transcript.blocks.map((b) => b.kind),
    ['user', 'assistant', 'end', 'note'],
  );
  assert.equal(
    transcript.blocks.at(-1).text,
    'python kernel reattached; its variables and jobs carried on',
  );
  api.answerHistory(() =>
    Promise.resolve({
      items: [
        message('user', 3, 3, 'next', 'model-two'),
        message('assistant', 4, 4, 'done', 'model-two'),
      ],
      newer: null,
    }),
  );
  await transcript.poll();
  assert.deepEqual(
    transcript.blocks.map((b) => b.kind),
    ['user', 'assistant', 'end', 'note', 'user', 'assistant', 'end'],
  );
  transcript.detach();
});

test('a run of job completion notes folds into one row and leaves other notes alone', async () => {
  api.reset(conversation());
  const transcript = new Transcript('session');
  await transcript.load();
  transcript.attach();
  const note = (sequence, text) => ({
    type: 'note',
    sequence,
    data: { entry_id: `n-${sequence}`, origin: 'daemon', text },
  });
  stream.emit({
    generation: 'g1',
    cursor: 1,
    events: [
      note(1, 'job finished (exit_code=0, ran 0.7s): make lint'),
      note(2, 'cell finished (status=error, ran 2.0s): await build_all()'),
      note(3, 'dawn changed work item 12 to done'),
    ],
  });
  const notes = transcript.groups.filter((g) => g.kind === 'note');
  assert.deepEqual(
    notes.map((g) => g.jobSummary),
    ['2 jobs and cells finished (1 failed) · make lint (+1)', undefined],
  );
  assert.equal(
    notes[0].text,
    'job finished (exit_code=0, ran 0.7s): make lint\ncell finished (status=error, ran 2.0s): await build_all()',
  );
  // The blocks themselves stay one per note, so a reload groups them the same way.
  assert.equal(transcript.blocks.filter((b) => b.kind === 'note').length, 3);
  transcript.detach();
});

test('thumbnailSource requests 256/512 edge variants only when the image exceeds them', () => {
  assert.deepEqual(
    thumbnailSource({
      src: 'data:image/png;base64,AA==',
      width: 2880,
      height: 1800,
    }),
    { src: 'data:image/png;base64,AA==' },
  );
  assert.deepEqual(
    thumbnailSource({
      src: '/api/sessions/s/history/1/image-0',
      width: 200,
      height: 150,
    }),
    { src: '/api/sessions/s/history/1/image-0' },
  );
  assert.deepEqual(
    thumbnailSource({
      src: '/api/sessions/s/history/1/image-0',
      width: 400,
      height: 300,
    }),
    {
      src: '/api/sessions/s/history/1/image-0?edge=256',
      srcset:
        '/api/sessions/s/history/1/image-0?edge=256 1x, /api/sessions/s/history/1/image-0 2x',
    },
  );
  assert.deepEqual(
    thumbnailSource({
      src: '/api/sessions/s/history/1/image-0',
      width: 2880,
      height: 1800,
    }),
    {
      src: '/api/sessions/s/history/1/image-0?edge=256',
      srcset:
        '/api/sessions/s/history/1/image-0?edge=256 1x, /api/sessions/s/history/1/image-0?edge=512 2x',
    },
  );
});

test('history and commit notifications can arrive independently for identical replies', async () => {
  api.reset([]);
  const transcript = new Transcript('session');
  transcript.entries = conversation();
  transcript.attach();
  const event = (type, data) => stream.emit({ events: [{ type, data }] });
  const keys = () =>
    transcript.groups
      .filter((row) => row.kind === 'assistant' && row.text === 'yes')
      .map((row) => row.key);
  try {
    event('text', { message_id: 'a', text: 'yes' });
    const first = { ...message('assistant', 3, 3, 'yes'), id: '3' };
    const second = { ...message('assistant', 4, 4, 'yes'), id: '4' };
    api.answerHistory(async () => ({ items: [first], newer: null }));
    await transcript.poll();
    assert.deepEqual(keys(), ['live:a']);
    event('committed', { high_water: 3, replaces_live_ids: ['a'] });
    event('text', { message_id: 'b', text: 'yes' });
    api.answerHistory(async () => ({ items: [second], newer: null }));
    await transcript.poll();
    assert.deepEqual(keys(), ['3', 'live:b']);
    event('committed', { high_water: 4, replaces_live_ids: ['b'] });
    await transcript.poll();
    assert.deepEqual(keys(), ['3', '4']);
  } finally {
    transcript.detach();
  }
});

test('a tool-only preview catches up while earlier history is still loading', async () => {
  api.reset([]);
  const reads = heldReads();
  const transcript = new Transcript('session');
  const opening = transcript.load(true);
  const catchUp = transcript.poll();
  const tail = await reads.next();
  assert.deepEqual(tail.at, { limit: 6 });
  const items = Array.from({ length: 6 }, (_, i) => ({
    ...entry('tool', i + 3, i + 3),
    tool: { name: 'python', tool_call_id: `call-${i}`, status: 'completed' },
  }));
  tail.resolve({ items, older: 3 });
  await opening;
  const work = transcript.groups[0];
  assert.equal(work.steps.length, 6);
  const earlier = transcript.loadOlder();
  const newer = await reads.next();
  const older = await reads.next();
  assert.deepEqual(newer.at, { after: 8 });
  assert.deepEqual(older.at, { before: 3 });
  newer.resolve({ items: [message('assistant', 9, 9, 'done')] });
  await catchUp;
  assert.equal(transcript.groups.at(-2).text, 'done');
  assert.equal(transcript.more, true);
  older.resolve({ items: conversation(), older: null });
  await earlier;
  assert.deepEqual(
    transcript.entries.map((row) => row.position),
    [1, 2, 3, 4, 5, 6, 7, 8, 9],
  );
  assert.equal(transcript.groups[2].key, work.key);
  assert.equal(transcript.more, false);
});

test('a page split mid-turn keeps its first rows when the earlier half arrives', async () => {
  api.reset([]);
  api.answerHistory(async (at) =>
    at?.before
      ? {
          items: [
            message('user', 1, 1, 'prompt', 'turn-one'),
            message('thinking', 2, 2, 'earlier thought', 'turn-one'),
          ],
          older: null,
        }
      : {
          items: [
            message('thinking', 3, 3, 'later thought', 'turn-one'),
            message('assistant', 4, 4, 'answer', 'turn-one'),
            message('user', 5, 5, 'next prompt', 'turn-two'),
          ],
          older: 3,
        },
  );
  const transcript = new Transcript('session');
  await transcript.load();
  const keys = transcript.groups.map((row) => row.key);
  await transcript.loadOlder();
  assert.deepEqual(
    transcript.groups.map((row) => row.key),
    ['entry-1', ...keys],
  );
  assert.equal(transcript.groups[1].steps.length, 2);
  transcript.detach();
});

test('a poll recovers a failed initial history read with earlier pages still available', async () => {
  api.reset([]);
  const first = message('user', 1, 1, 'first', 'first-turn');
  const second = message('user', 2, 2, 'second', 'second-turn');
  const third = message('user', 3, 3, 'third', 'third-turn');
  let reachable = false;
  api.answerHistory(async (at) => {
    if (!reachable) throw new Error('history unavailable');
    if (at?.before === 2) return { items: [first], older: null, newer: 2 };
    if (at?.after === 3) return { items: [], older: null, newer: null };
    return { items: [second, third], older: 2, newer: null };
  });

  const transcript = new Transcript('session');
  await transcript.load();
  assert.equal(transcript.error, 'history unavailable');

  reachable = true;
  await transcript.poll();
  await transcript.poll();
  await transcript.loadOlder();
  assert.deepEqual(
    transcript.groups.map((row) => row.key),
    ['entry-1', 'entry-2', 'entry-3'],
  );
  assert.equal(transcript.error, null);
  assert.equal(transcript.more, false);
});

function workspace(t) {
  const storage = new Map([['signer', 'a']]);
  const previous = Object.getOwnPropertyDescriptor(globalThis, 'localStorage');
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: {
      getItem: (key) => storage.get(key) ?? null,
      setItem: (key, data) => storage.set(key, data),
      removeItem: (key) => storage.delete(key),
    },
  });
  t.after(() => {
    cache.forgetWorkspace();
    if (previous) Object.defineProperty(globalThis, 'localStorage', previous);
    else delete globalThis.localStorage;
  });
  cache.openWorkspace('a', 'signer');
  return storage;
}

test('a restored chat paints before a read and requests only newer positions', async (t) => {
  const store = workspace(t);
  const page = [
    message('user', 1, 0, 'hello'),
    message('assistant', 2, 1, 'old'),
  ];
  api.reset(page);
  await new Transcript('session').load(true);
  cache.flushWorkspace();
  const raw = store.get('albedo.workspace.v1');
  assert.ok(raw);
  cache.forgetWorkspace();
  store.set('albedo.workspace.v1', raw);
  cache.openWorkspace('a', 'signer');
  const reads = heldReads();
  const chat = new Transcript('session');
  await chat.load(true);
  assert.equal(reads.length, 0);
  assert.deepEqual(chat.entries, page);
  const poll = chat.poll();
  const after = await reads.next();
  assert.deepEqual(after.at, { after: 2, limit: 6 });
  after.resolve({
    items: [message('assistant', 3, 2, 'new')],
    high_water: 3,
    newer: null,
  });
  await poll;
  assert.deepEqual(
    chat.entries.map((e) => e.position),
    [1, 2, 3],
  );
  const reopened = new Transcript('session');
  await reopened.load(true);
  const refresh = reopened.poll();
  (await reads.next()).resolve({ items: [], high_water: 1, newer: null });
  const fresh = await reads.next();
  assert.deepEqual(fresh.at, { limit: 6 });
  fresh.resolve({ items: [page[0]], older: null, high_water: 1 });
  await refresh;
  assert.deepEqual(reopened.entries, [page[0]]);
  cache.evictSession('session');
  assert.equal(cache.readTail('session'), undefined);
});

test('cache never keeps expanded output or half a shared position and cannot cross a pairing', async (t) => {
  const store = workspace(t);
  const tool = {
    ...entry('tool', 1, 1, 'tool-turn', [
      { kind: 'json', field: 'result', value: 'large secret result' },
      { kind: 'trace', trace: { activities: [] } },
    ]),
    tool: { name: 'python', tool_call_id: 'a', status: 'completed' },
  };
  const first = message('user', 2, 2, 'first');
  cache.writeTail('session', [tool, first], false, {});
  cache.flushWorkspace();
  assert.ok(!store.get('albedo.workspace.v1').includes('large secret result'));
  const cached = cache.readTail('session');
  assert.equal(cached.entries[0].content_complete, false);
  assert.equal(cached.entries[0].content[0].reference.field, 'result');
  const suffix = Array.from({ length: 31 }, (_, i) =>
    message('assistant', i + 2, i + 1, 'sample'),
  );
  cache.writeTail(
    'session',
    [tool, { ...tool, id: 'sibling' }, ...suffix],
    false,
    {},
  );
  assert.deepEqual(cache.readTail('session').entries, suffix);
  assert.equal(cache.readTail('session').more, true);
  store.set('signer', 'b');
  cache.flushWorkspace();
  assert.ok(!store.get('albedo.workspace.v1').includes('sample'));
  cache.openWorkspace('b', 'signer');
  assert.equal(cache.readTail('session'), undefined);
  assert.equal(store.has('albedo.workspace.v1'), false);
});

test('corrupt, expired and over-quota workspaces fall back to ordinary reads', (t) => {
  const store = workspace(t);
  const key = 'albedo.workspace.v1';
  const entry = message('user', 1, 0, 'one');
  const set = () => cache.writeTail('session', [entry], false, {});
  set();
  cache.flushWorkspace();
  const saved = JSON.parse(store.get(key));
  for (const bad of [
    '{',
    JSON.stringify({ ...saved, tails: [null] }),
    JSON.stringify({ ...saved, tails: [{ ...saved.tails[0], at: 1 }] }),
    JSON.stringify({
      ...saved,
      tails: [{ ...saved.tails[0], entries: [entry, entry] }],
    }),
  ]) {
    cache.forgetWorkspace();
    store.set(key, bad);
    cache.openWorkspace('a', 'signer');
    assert.equal(cache.readTail('session'), undefined);
  }
  cache.writeSummaries('first', {
    list: [
      {
        id: 's',
        activity: { lines: ['secret'] },
        pending_inputs: [{ text: 'secret' }],
        active_output: ['secret'],
      },
    ],
    agents: [],
  });
  assert.equal(cache.readSummaries('first').list.length, 1);
  assert.equal(cache.readSummaries('other').list.length, 0);
  cache.flushWorkspace();
  assert.ok(!store.get(key).includes('secret'));
  globalThis.localStorage.setItem = () => {
    throw Error('full');
  };
  set();
  cache.flushWorkspace();
  assert.ok(!store.has(key));
  assert.equal(cache.readTail('session'), undefined);
});

test('a late scrollback read cannot replace the new window after a long gap', async (t) => {
  workspace(t);
  cache.writeTail('session', [message('user', 5, 1, 'cached')], true, {});
  const chat = new Transcript('session');
  await chat.load(true);
  const reads = heldReads();
  const scrolling = chat.loadOlder();
  const old = await reads.next();
  chat.pending = [{ id: 'latest' }];
  const poll = chat.poll();
  (await reads.next()).resolve({ items: [], high_water: 15, newer: 11 });
  const latest = {
    ...message('user', 15, 2, 'new window'),
    input_id: 'latest',
  };
  (await reads.next()).resolve({ items: [latest], older: 15, high_water: 15 });
  await poll;
  old.resolve({ items: [message('user', 1, 0, 'old window')], older: null });
  await scrolling;
  assert.deepEqual(chat.entries, [latest]);
  assert.equal(chat.more, true);
  assert.deepEqual(chat.pending, []);
});

test('a linked chat neither restores nor saves a tail under the primary signer', async (t) => {
  const storage = workspace(t);
  const primary = message('assistant', 1, 0, 'primary');
  cache.writeTail('session', [primary], false, {});
  const remote = `${'a'.repeat(64)}~session`;
  const peer = message('assistant', 1, 0, 'peer reply');
  api.reset([peer]);
  const chat = new Transcript(remote);
  await chat.load(true);
  assert.deepEqual(chat.entries, [peer]);
  assert.deepEqual(cache.readTail('session').entries, [primary]);
  assert.equal(cache.readTail(remote), undefined);
  cache.flushWorkspace();
  assert.ok(!storage.get('albedo.workspace.v1').includes('peer reply'));
});
