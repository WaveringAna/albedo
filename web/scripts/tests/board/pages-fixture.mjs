// Pages of one browser, for tests of what two of them do to one board. Each
// loads the client's real modules for itself over the same storage, so a page
// knows of another only what the browser shows it. As between two processes of
// Chrome, that is late: until `hear`, a page reads what it read before.
import { after, before, beforeEach } from 'node:test';
import { fileURLToPath } from 'node:url';
import { compile, compileModule } from 'svelte/compiler';
import { createServer } from 'vite';

const stored = new Map();
let unheard = [];
/** The page whose code is running. The browser does not tell it of its own writes. */
let acting;
const read = (key) =>
  acting?.late.has(key) ? acting.late.get(key) : (stored.get(key) ?? null);
function write(key, value) {
  for (const page of pages)
    if (page === acting) page.late.delete(key);
    else if (!page.late.has(key)) page.late.set(key, stored.get(key) ?? null);
  if (value === null) stored.delete(key);
  else stored.set(key, value);
  unheard.push({ key, newValue: value, from: acting });
}
globalThis.localStorage = new Proxy(
  {
    getItem: read,
    setItem: (key, value) => write(key, String(value)),
    removeItem: (key) => write(key, null),
  },
  {
    ownKeys: () => [...stored.keys()],
    getOwnPropertyDescriptor: (_, key) =>
      stored.has(key)
        ? { enumerable: true, configurable: true, value: stored.get(key) }
        : undefined,
  },
);
/** What a page opened now would read. */
export const kept = (key) => JSON.parse(stored.get(key) ?? 'null');

// Compiled as a browser has it: the server's version saves nothing by itself.
const client = {
  name: 'svelte-in-a-page',
  enforce: 'post',
  transform(code, id) {
    const filename = id.split('?')[0];
    const options = { filename, generate: 'client', dev: false };
    if (/\.svelte\.[jt]s$/.test(filename))
      return compileModule(code, options).js;
    if (filename.endsWith('.svelte'))
      return compile(code, { ...options, css: 'injected' }).js;
  },
};

export const pages = [];
async function openPage() {
  const listeners = [];
  const server = await createServer({
    configFile: false,
    root: fileURLToPath(new URL('../../..', import.meta.url)),
    plugins: [client],
    resolve: { conditions: ['svelte', 'browser', 'module'] },
    ssr: {
      noExternal: [/^svelte/, 'esm-env', /^@xyflow/],
      resolve: { conditions: ['svelte', 'browser', 'module'] },
    },
    server: { middlewareMode: true, ws: false, watch: null },
    appType: 'custom',
    logLevel: 'error',
    optimizeDeps: { noDiscovery: true },
  });
  const page = {
    server,
    listeners,
    /** What the browser still shows this page of a record another has written. */
    late: new Map(),
    load: (path) => server.ssrLoadModule(path),
    /** Runs `work` as this page. */
    do(work) {
      const before = acting;
      acting = page;
      try {
        return work(page);
      } finally {
        acting = before;
      }
    },
  };
  pages.push(page);
  globalThis.window = {
    addEventListener: (type, heard) =>
      type === 'storage' && listeners.push(heard),
  };
  Object.assign(page, await page.load('/src/lib/board/board.svelte.ts'));
  page.flush = (await page.load('svelte')).flushSync;
  delete globalThis.window;
  return page;
}

/** Fake timers whose work runs as the page that set them. */
export function mockTimers(t) {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const mocked = globalThis.setTimeout;
  t.mock.method(globalThis, 'setTimeout', (work, ...rest) => {
    const page = acting;
    return mocked(() => (page ? page.do(work) : work()), ...rest);
  });
}

/** Each page sees and hears of what the others wrote, in order. Gives how many writes there were. */
export function hear() {
  let writes = 0;
  while (unheard.length) {
    writes++;
    const { from, ...change } = unheard.shift();
    for (const page of pages) {
      page.late.delete(change.key);
      if (page !== from)
        page.do(() => page.listeners.forEach((heard) => heard(change)));
    }
  }
  return writes;
}

before(async () => {
  // What Svelte looks up on a page as it loads. Nothing is ever drawn here.
  class Node {
    get firstChild() {
      return null;
    }
    get nextSibling() {
      return null;
    }
  }
  class Element extends Node {}
  Object.assign(globalThis, {
    Node,
    Element,
    HTMLElement: class extends Element {},
    SVGElement: class extends Element {},
    Text: class extends Node {},
    Comment: class extends Node {},
    location: new URL('http://albedo.test/'),
    history: { replaceState() {}, pushState() {} },
    addEventListener: (type, heard) =>
      type === 'storage' && acting?.listeners.push(heard),
    removeEventListener() {},
    matchMedia: () => ({
      matches: false,
      addEventListener() {},
      removeEventListener() {},
    }),
    requestAnimationFrame: () => 0,
    cancelAnimationFrame() {},
    CSS: { escape: String },
    document: {
      querySelector: () => null,
      querySelectorAll: () => [],
      getElementById: () => null,
      addEventListener() {},
      removeEventListener() {},
    },
  });
  for (let n = 0; n < 2; n++) await openPage();
});
after(() => Promise.all(pages.map(({ server }) => server.close())));
beforeEach(() => {
  stored.clear();
  unheard = [];
  for (const page of pages) page.late.clear();
});
