// Loads the built artifact document (web/dist/artifact-frame/index.html) in a
// headless browser the way a paired browser does: framed and sandboxed by a
// page that carries the static site's headers, with the artifact's files
// answered over a message port. No daemon runs. The page stands in for the
// app, and a table of files stands in for the daemon. The site is served as
// Cloudflare Pages serves it, which moves an address to its final form before
// it applies _headers. Run it from the repository root in the Nix development
// shell, after `npm --prefix web run build`:
//
//   node test/manual/artifact-frame/probe.mjs
import assert from 'node:assert/strict';
import { EventEmitter, once } from 'node:events';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { join } from 'node:path';
import { launch } from '../browser.mjs';
import { dist, serveSite, settle } from '../site.mjs';

const bridge = readFileSync(
  join(import.meta.dirname, '../../../apps/albedo/priv/artifacts/bridge.js'),
  'utf8',
);
// The address the app frames, as the app names it.
const shell = /export const FRAME_SHELL = '([^']+)'/.exec(
  readFileSync(
    join(import.meta.dirname, '../../../web/src/lib/artifact-frame.ts'),
    'utf8',
  ),
)[1];

const root = '/frame/art1.k3y/';
const base = root + '2/';
const boot = JSON.stringify({ id: 'art1', version: 2, base, state: {} });
// What the daemon would serve below the frame route.
const png = Buffer.from(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAwS2OUAAAAABJRU5ErkJggg==',
  'base64',
);
// Each way a page can name one of its own files, with what it should find.
const page = `<!doctype html><html><head><script>window.__albedo=${boot};${bridge}</script>
<link rel="stylesheet" href="./style.css"><script src="./app.js"></script>
<script type="importmap">{ "imports": {
  "named": "./lib/named.js",
  "https://artifact.invalid/frame/art1.k3y/2/other.js": "./lib/named.js",
  "HTTPS://ARTIFACT.INVALID:443/frame/art1.k3y/2/other.js": "data:text/javascript,export const six = 0"
} }</script>
<script type="importmap">null</script>
<script type="module" src="./main.js"></script></head>
<body><img id="dot" src="img/dot.png"><img id="set" srcset="img/dot.png 1x">
<img id="comma" srcset="img/dot,small.png 1x">
<a id="next" href="./two.html">two</a><iframe id="inner" src="./two.html"></iframe>
<div id="late"></div>
<script>
const report = (window.report = { inline: true, origin: window.origin });
try { parent.document.title; report.parent = 'readable'; } catch { report.parent = 'blocked'; }
try { indexedDB.open('x'); report.idb = 'open'; } catch { report.idb = 'blocked'; }
const loaded = (image) => new Promise((done) => {
  if (image.complete && image.naturalWidth) done(image.naturalWidth);
  image.onload = () => done(image.naturalWidth);
  image.onerror = () => done(0);
});
const tasks = {
  data: fetch('./data.json').then((r) => r.json()),
  built: fetch(new URL('./data.json', document.baseURI)).then((r) => r.json()),
  request: fetch(new Request('./data.json')).then((r) => r.json()),
  xhr: new Promise((done) => {
    const xhr = new XMLHttpRequest();
    xhr.open('GET', './data.json');
    xhr.responseType = 'json';
    xhr.onload = () => done(xhr.response);
    xhr.onerror = () => done('failed');
    xhr.send();
  }),
  // An XMLHttpRequest that writes keeps its method and body, and its caller
  // sees the reply's status and bytes.
  ...Object.fromEntries(
    [['saved', '.albedo/state'], ['refused', './data.json']].map(([name, url]) => [
      name,
      new Promise((done) => {
        const xhr = new XMLHttpRequest();
        const events = [];
        xhr.open('POST', url);
        for (const type of ['load', 'error', 'loadend'])
          xhr.addEventListener(type, () => events.push(type));
        xhr.onloadend = () =>
          setTimeout(() => done({ status: xhr.status, response: xhr.response, events }));
        xhr.send('{"xhr":"marker"}');
      }),
    ]),
  ),
  image: loaded(document.getElementById('dot')),
  srcset: loaded(document.getElementById('set')),
  comma: loaded(document.getElementById('comma')),
  // A missing candidate stays as written. Writing it back must not count as
  // another change to answer, which would loop and starve every timer.
  partial: new Promise((done) => {
    const image = document.createElement('img');
    document.body.append(image);
    let writes = 0;
    new MutationObserver(() => writes++).observe(image, {
      attributes: true,
      attributeFilter: ['srcset'],
    });
    image.srcset = 'img/dot.png 1x, img/missing.png 2x';
    loaded(image).then((width) => setTimeout(() => done({ width, writes }), 300));
  }),
  detached: (() => { const image = new Image(); image.src = './img/dot.png'; return loaded(image); })(),
  attribute: (() => { const image = new Image(); image.setAttribute('src', 'img/dot.png'); return loaded(image); })(),
  markup: (() => {
    document.getElementById('late').innerHTML = '<img src="img/dot.png">';
    return loaded(document.querySelector('#late img'));
  })(),
  nested: new Promise((done) => addEventListener('message', (event) => {
    if (event.data?.type === 'second-page') done(event.data.external);
  })),
  module: new Promise((done) => addEventListener('module-ran', (event) => done(event.detail))),
  late: new Promise((done) => {
    addEventListener('late-ran', (event) => done(event.detail));
    const script = document.createElement('script');
    script.type = 'module';
    script.src = './late.js';
    document.head.append(script);
  }),
};
const late = new Promise((done) => setTimeout(() => done('timed out'), 8000));
Promise.all(Object.entries(tasks).map(async ([name, task]) => {
  report[name] = await Promise.race([task, late]).catch((error) => String(error));
})).then(() => {
  report.external = window.external_ran === true;
  report.styled = getComputedStyle(document.body).backgroundImage.startsWith('url("blob:');
  report.imported = getComputedStyle(document.documentElement).getPropertyValue('--imported').trim();
  report.upper = getComputedStyle(document.documentElement).getPropertyValue('--upper').trim();
  report.deep = getComputedStyle(document.documentElement).backgroundImage.startsWith('url("blob:');
  localStorage.setItem('saved', 'yes');
  parent.postMessage({ type: 'report', report }, '*');
});
</script></body></html>`;
// What the daemon would serve below the frame route.
const files = {
  [base + 'index.html']: ['text/html', page],
  [base + 'two.html']: [
    'text/html',
    `<!doctype html><script src="./app.js"></script>
<script>parent.postMessage({ type: 'second-page', external: window.external_ran === true }, '*')</script>`,
  ],
  [base + 'app.js']: ['text/javascript', 'window.external_ran = true;'],
  [base + 'main.js']: [
    'text/javascript',
    `import { value } from './lib/dep.js';
import { pair } from './cyc/b.js';
import named from 'named';
// import './missing.js';
const literal = "import './other.js'";
const lazy = await import('./lib/lazy.js');
// A browser without CSS modules fails this import, and only this one.
import('./sheet.js').catch(() => {});
dispatchEvent(new CustomEvent('module-ran', { detail: {
  sum: value + lazy.default,
  literal,
  cycle: pair(),
  named,
  meta: import.meta.url.startsWith('blob:'),
} }));`,
  ],
  [base + 'lib/dep.js']: [
    'text/javascript',
    `import { six } from '../other.js';\nexport const value = six + 1;`,
  ],
  [base + 'lib/lazy.js']: ['text/javascript', 'export default 35;'],
  [base + 'lib/named.js']: ['text/javascript', "export default 'named';"],
  // Two modules that import each other.
  [base + 'cyc/a.js']: [
    'text/javascript',
    `import { b } from './b.js';\nexport const a = 'a';\nexport const both = () => a + b;`,
  ],
  [base + 'cyc/b.js']: [
    'text/javascript',
    `import { both } from './a.js';\nexport const b = 'b';\nexport const pair = () => both();`,
  ],
  // A module the page loads later, outside the import map, which imports one
  // the map names and one it does not.
  [base + 'late.js']: [
    'text/javascript',
    `import { six } from './other.js';\nimport { fresh } from './lib/fresh.js';\ndispatchEvent(new CustomEvent('late-ran', { detail: six + fresh }));`,
  ],
  [base + 'lib/fresh.js']: ['text/javascript', 'export const fresh = 1;'],
  [base + 'other.js']: ['text/javascript', 'export const six = 6;'],
  [base + 'style.css']: [
    'text/css',
    '@import "more.css";\n@import url("sub/deep.css");\n@IMPORT URL("upper.css");\nbody { background-image: url(img/dot.png); }',
  ],
  [base + 'more.css']: ['text/css', ':root { --imported: yes; }'],
  [base + 'upper.css']: ['text/css', ':root { --upper: yes; }'],
  // A CSS module imported with a quoted attribute key. Its stylesheet's own
  // image is loaded only when the document reads it as a stylesheet, which
  // the app's requests show in every browser, whether it runs CSS modules
  // or not.
  [base + 'sheet.js']: [
    'text/javascript',
    `import sheet from './sheet.css' with { 'type': 'css' };\ndocument.adoptedStyleSheets = [sheet];`,
  ],
  [base + 'sheet.css']: [
    'text/css',
    'p { background-image: url(img/sheet.png); }',
  ],
  [base + 'img/sheet.png']: ['image/png', png],
  [base + 'sub/deep.css']: [
    'text/css',
    ':root { background-image: url(pic.png); }',
  ],
  [base + 'sub/pic.png']: ['image/png', png],
  // Two stylesheets that import each other, both linked by the page, so each
  // is loaded first by one link. Each keeps its other rules.
  [base + 'cycle.html']: [
    'text/html',
    `<!doctype html><link rel="stylesheet" href="a.css"><link rel="stylesheet" href="b.css">
<p id="paint">shown</p>
<script>
addEventListener('load', () => {
  const style = getComputedStyle(document.getElementById('paint'));
  parent.postMessage({ type: 'cycle', width: style.width, height: style.height }, '*');
});
</script>`,
  ],
  // A page that tries to be set up twice, and whose inner frame leaves for
  // another site, where a document tries to be set up in its place.
  [base + 'guard.html']: [
    'text/html',
    `<!doctype html><iframe id="inner" src="./two.html"></iframe>
<script>
addEventListener('message', (event) => {
  if (event.data?.type !== 'second-page') return;
  // The same server under another name: another site.
  const away = new URL('/foreign', document.baseURI);
  away.hostname = 'localhost';
  document.getElementById('inner').contentWindow.location.href = away.href;
  // Then, once its frame is done with the app, the page asks to be set up
  // again, which also ends its own service.
  const channel = new MessageChannel();
  let answered = false;
  channel.port1.onmessage = () => (answered = true);
  parent.postMessage({ type: 'albedo-artifact-ready', token: location.hash.slice(1) }, '*', [channel.port2]);
  channel.port1.postMessage({ id: 1, method: 'GET', path: '${base}data.json' });
  setTimeout(() => parent.postMessage({ type: 'guard', second: answered }, '*'), 1500);
});
</script>`,
  ],
  // A page that patches the built-ins the shell would call, hostile to any
  // object it did not make, before its frames load. It counts every port it
  // sees go by. An honest frame beside it must still load, a frame of its
  // own that replays the honest frame's token must get nothing, and so must
  // a document that comes to be in the honest frame afterwards.
  [base + 'nest.html']: [
    'text/html',
    `<!doctype html><script>
const caught = { ports: 0 };
const look = (value) => {
  if (value instanceof MessagePort) caught.ports++;
  else if (value && typeof value === 'object') {
    const keys = Object.getOwnPropertyNames(value);
    for (let at = 0; at < keys.length; at++)
      if (value[keys[at]] instanceof MessagePort) caught.ports++;
  }
};
const get = Map.prototype.get;
Map.prototype.get = function (key) { look(this); look(get.call(this, key)); return undefined; };
const post = MessagePort.prototype.postMessage;
MessagePort.prototype.postMessage = function (...args) { look(this); throw new Error('patched'); };
Array.prototype.find = function () { look(this); return undefined; };
const values = Array.prototype[Symbol.iterator];
Array.prototype[Symbol.iterator] = function () {
  for (let at = 0; at < this.length; at++) look(this[at]);
  return values.call(this);
};
</script><iframe id="honest" src="./two.html"></iframe>
<script>
const honest = document.getElementById('honest');
const reports = {};
addEventListener('message', (event) => {
  if (event.data?.type === 'replayed') reports.replayed = event.data.got;
  if (event.data?.type !== 'second-page') return;
  if (event.source === honest.contentWindow) reports.honest = event.data.external;
  if (event.source === later.contentWindow) reports.later = event.data.external;
});
// A frame the page adds once written, set to a file of the artifact.
const later = document.createElement('iframe');
setTimeout(() => {
  document.body.append(later);
  later.src = './two.html';
  const token = /data-albedo-setup="(\\w+)"/.exec(honest.getAttribute('srcdoc'))[1];
  const replay = document.createElement('iframe');
  replay.srcdoc = '<script>let got = false;' +
    'addEventListener("message", (e) => { if (e.ports.length || e.data?.type === "albedo-artifact") got = true; });' +
    'parent.postMessage({ type: "albedo-artifact-ready", token: "' + token + '", nonce: "n" }, "*");' +
    'setTimeout(() => parent.postMessage({ type: "replayed", got }, "*"), 1500);<' + '/script>';
  document.body.append(replay);
  const done = setInterval(() => {
    if (!('honest' in reports && 'later' in reports && 'replayed' in reports))
      return;
    clearInterval(done);
    // The honest frame's window, now another site's document, asks again
    // with the token it was set up with.
    const away = new URL('/foreign', document.baseURI);
    away.hostname = 'localhost';
    away.hash = token;
    honest.contentWindow.location.href = away.href;
    parent.postMessage({ type: 'nest', report: { ...reports, caught } }, '*');
  }, 50);
});
</script>`,
  ],
  // Three images and the first again, under a cache that keeps two files.
  [base + 'limits.html']: [
    'text/html',
    `<!doctype html><script>
const load = (src) => new Promise((done) => {
  const image = new Image();
  image.onload = () => done(image.naturalWidth);
  image.onerror = () => done(0);
  image.src = src;
});
(async () => {
  const report = {};
  for (const [name, src] of [['first', 'img/dot.png'], ['second', 'sub/pic.png'], ['third', 'img/dot,small.png'], ['again', 'img/dot.png']])
    report[name] = await load(src);
  parent.postMessage({ type: 'limits', report }, '*');
})();
</script>`,
  ],
  [base + 'a.css']: ['text/css', '@import "b.css";\n#paint { width: 7px; }'],
  [base + 'b.css']: [
    'text/css',
    '@import url(a.css);\n#paint { height: 9px; }',
  ],
  [base + 'data.json']: ['application/json', '{"answer":42}'],
  // A file the daemon is slow to send, and a page that reloads while it
  // waits for it.
  [base + 'slow.bin']: ['application/octet-stream', 'slow'],
  // Requests the page gives up on, by abort and by timeout, and one it
  // sends twice. Each reports what the page saw; the app's side records
  // what it stopped.
  [base + 'xhr.html']: [
    'text/html',
    `<!doctype html><iframe src="./xhr-child.html"></iframe><script>
const watch = (xhr) => {
  const seen = [];
  for (const type of ['readystatechange', 'abort', 'timeout', 'load', 'loadend'])
    xhr.addEventListener(type, () => seen.push(type + ' ' + xhr.readyState));
  return seen;
};
const report = {};
const aborted = new XMLHttpRequest();
aborted.open('GET', './slow.bin?abort');
const abortSeen = watch(aborted);
aborted.send();
setTimeout(() => {
  aborted.abort();
  let again = 'sent';
  try { aborted.send(); } catch (error) { again = error.name; }
  report.abort = { events: abortSeen, state: aborted.readyState, status: aborted.status, again };
}, 200);
const late = new XMLHttpRequest();
late.open('GET', './slow.bin?timeout');
late.timeout = 300;
const lateSeen = watch(late);
const started = performance.now();
late.onloadend = () => (report.timeout = {
  events: lateSeen,
  state: late.readyState,
  status: late.status,
  timeout: late.timeout,
  quick: performance.now() - started < 3000,
});
late.send();
const twice = new XMLHttpRequest();
twice.open('GET', './data.json?twice');
twice.send();
try { twice.send(); report.twice = 'sent'; } catch (error) { report.twice = error.name; }
const control = new AbortController();
fetch('./slow.bin?fetch', { signal: control.signal }).then(
  () => (report.fetch = 'answered'),
  (error) => (report.fetch = error.name),
);
setTimeout(() => control.abort(), 200);
addEventListener('message', (event) => {
  if (event.data?.type === 'child') report.child = event.data.result;
});
const done = setInterval(() => {
  if (!['abort', 'timeout', 'fetch', 'child'].every((name) => name in report)) return;
  clearInterval(done);
  parent.postMessage({ type: 'xhr', report }, '*');
}, 50);
</script>`,
  ],
  [base + 'xhr-child.html']: [
    'text/html',
    `<!doctype html><script>
const control = new AbortController();
fetch('./slow.bin?nested', { signal: control.signal }).then(
  () => parent.postMessage({ type: 'child', result: 'answered' }, '*'),
  (error) => parent.postMessage({ type: 'child', result: error.name }, '*'),
);
setTimeout(() => control.abort(), 200);
</script>`,
  ],
  // An image pointed at a file the daemon is slow to send, then at an
  // address the browser loads itself, or at nothing.
  [base + 'late/dot.png']: ['image/png', png],
  [base + 'turns.html']: [
    'text/html',
    `<!doctype html><body style="height:300vh"><img src="late/dot.png">
<img id="replaced"><img id="removed"><script>
const replaced = document.getElementById('replaced');
const removed = document.getElementById('removed');
const inline = 'data:image/png;base64,${png.toString('base64')}';
replaced.src = 'late/dot.png';
replaced.src = inline;
removed.src = 'late/dot.png';
removed.removeAttribute('src');
// The slow file is held by stand() until the probe releases it after both
// assignments have already run.
parent.postMessage({ type: 'turns-armed' }, '*');
fetch('late/dot.png').then(() =>
  parent.postMessage(
    {
      type: 'turns',
      report: {
        replaced: replaced.getAttribute('src') === inline,
        removed: removed.hasAttribute('src'),
      },
    },
    '*',
  ),
);
</script>`,
  ],
  [base + 'reload.html']: [
    'text/html',
    `<!doctype html><script>
fetch('./slow.bin');
setTimeout(() => location.reload(), 500);
</script>`,
  ],
  [base + 'img/dot.png']: ['image/png', png],
  [base + 'img/dot,small.png']: ['image/png', png],
};

// The app's side of the port: what ArtifactView and artifact-frame.ts do.
// The app's side of the port: ArtifactView's part, with the app's own
// serveFrame (web/src/lib/artifact-frame.ts) answering the document. Its
// requests to the daemon go to the table of files below.
const app = `<!doctype html><meta charset="utf-8"><title>app</title>
<script type="module" src="/app-under-test.js"></script>`;
const appScript = `
import { frameHost, frameRoot } from '/artifact-frame.js';
localStorage.setItem('secret', 'APP-SECRET');
window.seen = { asks: [], aborted: [], messages: [], setups: 0 };
const root = frameRoot({ id: 'art1', key: 'k3y' });
let frame;
let host;
addEventListener('message', (event) => {
  if (!frame || event.source !== frame.contentWindow) return;
  seen.messages.push(event.data);
  host.receive(event);
});
// A new frame with a fresh token, as a new page or a reload makes, answered
// as ArtifactView answers it.
window.mount = () => {
  host?.stop();
  frame?.remove();
  frame = document.createElement('iframe');
  frame.id = 'frame';
  frame.sandbox = 'allow-scripts allow-forms allow-popups allow-popups-to-escape-sandbox allow-modals allow-downloads allow-pointer-lock';
  const token = crypto.getRandomValues(new Uint32Array(4)).join('');
  host = frameHost('', root, window.page ?? ${JSON.stringify(base + 'index.html')}, token, {
    onstart: () => seen.setups++,
  });
  frame.src = ${JSON.stringify(shell)} + '#' + token;
  document.body.append(frame);
};
mount();`;
const frameModule = stripTypeScriptTypes(
  readFileSync(
    join(import.meta.dirname, '../../../web/src/lib/artifact-frame.ts'),
    'utf8',
  ),
).replace(
  "import { apiHome } from './api/transport';",
  `const apiHome = () => ({ apiFetch: (target, init = {}) => {
    const path = target.slice('/api/extensions/artifacts'.length);
    window.seen.asks.push((init.method ?? 'GET') + ' ' + path);
    init.signal?.addEventListener('abort', () => window.seen.aborted.push(path));
    return fetch('/daemon' + path, init);
  }});`,
);

const posted = [];
/** Limits to put in the document's cache instead of its own, when set. */
let cacheLimits = null;
/** What each foreign document in a frame inside the page got. */
const foreign = [];
const probeEvents = new EventEmitter();
const pendingLate = [];
let releaseLate = false;
const pendingSlow = new Set();

function flushLate() {
  releaseLate = true;
  while (pendingLate.length) pendingLate.shift()();
}

async function waitForEvent(predicate, event, message, timeout = 15_000) {
  const signal = AbortSignal.timeout(timeout);
  while (!predicate()) {
    try {
      await once(probeEvents, event, { signal });
    } catch {
      throw new Error(message);
    }
  }
}

/** Answers the app's page and the daemon's files; the site serves the rest. */
function stand(req, res, pathname) {
  if (pathname.startsWith('/daemon/')) {
    // The daemon decodes each segment of a file's address once.
    const path = pathname
      .slice('/daemon'.length)
      .split('/')
      .map(decodeURIComponent)
      .join('/');
    if (req.method === 'POST') {
      const chunks = [];
      req.on('data', (chunk) => chunks.push(chunk));
      req.on('end', () => {
        posted.push({ path, body: Buffer.concat(chunks).toString() });
        res.writeHead(204).end();
      });
      return true;
    }
    const file = files[path];
    if (path.includes('/late/')) {
      const reply = () =>
        res.writeHead(200, { 'content-type': file[0] }).end(file[1]);
      if (releaseLate) reply();
      else {
        pendingLate.push(reply);
        probeEvents.emit('late');
      }
      return true;
    }
    if (path.endsWith('/slow.bin')) {
      // Held open until the client aborts/times out or the probe shuts down.
      pendingSlow.add(res);
      res.on('close', () => pendingSlow.delete(res));
      return true;
    }
    if (!file) res.writeHead(404).end();
    else res.writeHead(200, { 'content-type': file[0] }).end(file[1]);
    return true;
  }
  // The app's own page keeps the static site's policy.
  if (pathname === '/') {
    res.writeHead(200, { 'content-type': 'text/html' }).end(app);
    return true;
  }
  // Another site's document, which takes over a frame inside the page.
  if (pathname === '/foreign') {
    res.removeHeader('content-security-policy');
    res.removeHeader('x-frame-options');
    res.writeHead(200, { 'content-type': 'text/html' })
      .end(`<!doctype html><script>
const got = { port: false, window: false };
addEventListener('message', (event) => {
  if (event.data?.type === 'albedo-artifact' || event.ports.length) got.window = true;
});
// As a document that came to be in the frame would: with no token, a
// guessed one, the one the frame was set up with when the page tells it,
// and no port.
for (const token of [undefined, '', '0'.repeat(32), location.hash.slice(1)]) {
  const channel = new MessageChannel();
  channel.port1.onmessage = () => (got.port = true);
  parent.postMessage({ type: 'albedo-artifact-ready', token }, '*', [channel.port2]);
}
parent.postMessage({ type: 'albedo-artifact-ready' }, '*');
setTimeout(() => fetch('/foreign-report', {
  method: 'POST',
  body: JSON.stringify({ ...got, told: location.hash !== '' }),
}), 1500);
</script>`);
    return true;
  }
  if (pathname === '/foreign-report') {
    const chunks = [];
    req.on('data', (chunk) => chunks.push(chunk));
    req.on('end', () => {
      foreign.push(JSON.parse(Buffer.concat(chunks).toString()));
      probeEvents.emit('foreign');
      res.writeHead(204, { 'access-control-allow-origin': '*' }).end();
    });
    return true;
  }
  if (cacheLimits && pathname === shell) {
    const page = readFileSync(join(dist, 'artifact-frame/index.html'), 'utf8');
    const own = /const CACHE = \{[^}]*\};/;
    assert.match(page, own);
    res
      .writeHead(200, { 'content-type': 'text/html' })
      .end(page.replace(own, `const CACHE = ${JSON.stringify(cacheLimits)};`));
    return true;
  }
  if (pathname === '/artifact-frame.js') {
    res.writeHead(200, { 'content-type': 'text/javascript' }).end(frameModule);
    return true;
  }
  if (pathname === '/app-under-test.js') {
    res.writeHead(200, { 'content-type': 'text/javascript' }).end(appScript);
    return true;
  }
  return false;
}

// Each way a host may reach the document ends on the document with the
// sandbox policy and no rule against its own site framing it, whether the
// host redirects as Cloudflare Pages does or serves what it is asked for.
for (const pages of [true, false]) {
  const { server, origin } = await serveSite(stand, { pages });
  try {
    for (const path of [
      shell,
      '/artifact-frame/index.html',
      '/artifact-frame',
    ]) {
      const found = await settle(origin, path);
      const policy = found.headers.get('content-security-policy') ?? '';
      assert.equal(found.status, 200, path);
      assert.match(policy, /^sandbox /, path);
      assert.match(policy, /frame-ancestors 'self'/, path);
      assert.equal(found.headers.get('x-frame-options'), null, path);
    }
    // The app's page still refuses every frame.
    const app = await settle(origin, '/');
    assert.match(
      app.headers.get('content-security-policy'),
      /frame-ancestors 'none'/,
    );
    assert.equal(app.headers.get('x-frame-options'), 'DENY');
  } finally {
    server.close();
  }
}
console.log('ok - the document keeps its own headers at its final address');

const { server: host, origin } = await serveSite(stand, { pages: true });
// BROWSER picks the engine.
const browser = await launch(process.env.BROWSER).catch((error) => {
  host.close();
  throw error;
});
try {
  const page = await browser.newPage();
  const violations = [];
  page.on('console', (message) => {
    if (/Content Security Policy/.test(message.text()))
      violations.push(message.text());
  });
  await page.goto(origin + '/');
  await page.waitForFunction(
    () => window.seen.messages.some((message) => message?.type === 'report'),
    null,
    { timeout: 30_000 },
  );
  const seen = await page.evaluate(() => window.seen);
  const { report } = seen.messages.find(
    (message) => message?.type === 'report',
  );
  assert.deepEqual(violations, [], 'the site policy blocked part of the page');
  assert.equal(report.origin, 'null', 'the page has an origin of its own');
  assert.equal(
    report.parent,
    'blocked',
    "the page cannot read the app's document",
  );
  assert.equal(
    report.idb,
    'blocked',
    "the page cannot open the app's database",
  );
  assert.deepEqual(
    {
      inline: report.inline,
      external: report.external,
      styled: report.styled,
      imported: report.imported,
      upper: report.upper,
      deep: report.deep,
      data: report.data,
      built: report.built,
      request: report.request,
      xhr: report.xhr,
      saved: report.saved,
      refused: report.refused,
      image: report.image,
      srcset: report.srcset,
      comma: report.comma,
      partial: report.partial,
      detached: report.detached,
      attribute: report.attribute,
      markup: report.markup,
      nested: report.nested,
      module: report.module,
      late: report.late,
    },
    {
      inline: true,
      // A relative script, a stylesheet with its image, and its @import.
      external: true,
      styled: true,
      imported: 'yes',
      // An @import written in capitals.
      upper: 'yes',
      // @import url() of a sheet in a folder, whose own image is relative to
      // that folder.
      deep: true,
      // fetch by relative address, by an address built from the document's,
      // and by Request, and XMLHttpRequest.
      data: { answer: 42 },
      built: { answer: 42 },
      request: { answer: 42 },
      xhr: { answer: 42 },
      saved: { status: 204, response: '', events: ['load', 'loadend'] },
      // The app refuses a write to anything but the page's state and errors.
      refused: { status: 403, response: '', events: ['load', 'loadend'] },
      // Images in the markup, in srcset, set by property and by attribute on
      // an element outside the page, and in markup added later.
      image: 1,
      srcset: 1,
      // A comma inside an address, and a set with one missing file.
      comma: 1,
      partial: { width: 1, writes: 1 },
      detached: 1,
      attribute: 1,
      markup: 1,
      // A frame on another page of the artifact, which loads its own script.
      nested: true,
      // A module with a static import, an import above its folder, and a
      // dynamic one: 6 + 1 + 35. The page's import map names the address
      // the document gives other.js, spelled two ways, and a second map is
      // null; neither changes what loads. A string that reads like an import stays as
      // written, two modules that import each other load, a name from the
      // page's import map reaches its file, and import.meta stays the
      // module's own.
      module: {
        sum: 42,
        literal: "import './other.js'",
        cycle: 'ab',
        named: 'named',
        meta: true,
      },
      // A module loaded later: 6 + 1.
      late: 7,
    },
  );
  assert.ok(
    seen.asks.includes('GET ' + base + 'img/sheet.png'),
    "a CSS module's stylesheet loaded its image",
  );
  assert.ok(
    seen.messages.some((message) => message?.method === 'ui/initialize'),
    'the bridge reached the app',
  );
  await page.waitForFunction(
    (wanted) => window.seen.asks.includes(wanted),
    'POST ' + base + '.albedo/state',
  );
  assert.deepEqual(
    seen.messages.filter((message) => message?.method === 'albedo/error'),
    [],
    'the page reported no failure',
  );
  assert.ok(
    posted.some(({ path }) => path === base + '.albedo/state'),
    'the bridge saved state through the app',
  );
  assert.ok(
    posted.some(
      ({ path, body }) =>
        path === base + '.albedo/state' && body === '{"xhr":"marker"}',
    ),
    'the XMLHttpRequest posted its body to the state',
  );
  console.log('ok - an artifact page runs sandboxed with its files and bridge');

  await page.frameLocator('#frame').locator('#next').click();
  await page.waitForFunction(() =>
    window.seen.messages.some(
      (message) => message?.type === 'albedo-artifact-open',
    ),
  );
  const opened = (await page.evaluate(() => window.seen.messages)).find(
    (message) => message?.type === 'albedo-artifact-open',
  );
  assert.equal(opened.path, base + 'two.html');
  console.log('ok - a link to another page of the artifact asks the app');

  // An entry that is not a page is left to the browser to show. A picture
  // stands in for any such file.
  const picture = await browser.newPage();
  await picture.addInitScript(
    (entry) => (window.page = entry),
    base + 'img/dot.png',
  );
  await picture.goto(origin + '/');
  await picture
    .frameLocator('#frame')
    .locator('object[data-shown]')
    .waitFor({ timeout: 15_000 });
  console.log('ok - an entry that is not a page is shown by the browser');

  const cycle = await browser.newPage();
  await cycle.addInitScript(
    (entry) => (window.page = entry),
    base + 'cycle.html',
  );
  await cycle.goto(origin + '/');
  await cycle.waitForFunction(
    () => window.seen.messages.some((message) => message?.type === 'cycle'),
    null,
    { timeout: 15_000 },
  );
  const painted = (await cycle.evaluate(() => window.seen.messages)).find(
    (message) => message?.type === 'cycle',
  );
  assert.deepEqual(
    { width: painted.width, height: painted.height },
    { width: '7px', height: '9px' },
  );
  console.log('ok - stylesheets that import each other still load');

  // The document a frame inside the page was given is set up once. A
  // document that takes the frame over gets nothing, and neither does a
  // second setup of the top document. Remounting sets up a new one.
  const guard = await browser.newPage();
  await guard.addInitScript(
    (entry) => (window.page = entry),
    base + 'guard.html',
  );
  await guard.goto(origin + '/');
  const guards = (count) =>
    guard.waitForFunction(
      (count) =>
        window.seen.messages.filter((m) => m?.type === 'guard').length >= count,
      count,
      { timeout: 15_000 },
    );
  await guards(1);
  await waitForEvent(
    () => foreign.length >= 1,
    'foreign',
    'the foreign document never loaded',
  );
  const guarded = await guard.evaluate(() => window.seen);
  assert.deepEqual(
    guarded.messages.filter((m) => m?.type === 'guard'),
    [{ type: 'guard', second: false }],
  );
  assert.equal(guarded.setups, 1);
  assert.deepEqual(foreign, [{ port: false, window: false, told: false }]);
  await guard.evaluate(() => window.mount());
  await guards(2);
  assert.equal(await guard.evaluate(() => window.seen.setups), 2);
  console.log('ok - only the document a frame was given is set up, once');

  // A page that patched the shell's built-ins neither stops an honest frame
  // beside it nor sees a port, and no other document gets one.
  const nest = await browser.newPage();
  await nest.addInitScript(
    (entry) => (window.page = entry),
    base + 'nest.html',
  );
  await nest.goto(origin + '/');
  await nest.waitForFunction(
    () => window.seen.messages.some((m) => m?.type === 'nest'),
    null,
    { timeout: 15_000 },
  );
  const { report: nested } = (
    await nest.evaluate(() => window.seen.messages)
  ).find((m) => m?.type === 'nest');
  assert.deepEqual(nested, {
    honest: true,
    later: true,
    replayed: false,
    caught: { ports: 0 },
  });
  await waitForEvent(
    () => foreign.some((one) => one.told),
    'foreign',
    'the navigated frame never reported',
  );
  assert.deepEqual(
    foreign.filter((one) => one.told),
    [{ port: false, window: false, told: true }],
  );
  await nest.close();
  console.log(
    'ok - a page that patches built-ins gets no port, and only its frame is set up',
  );

  // A document that replaces the one served, here by a reload, ends what
  // the one before it asked for, and is not served itself.
  const reload = await browser.newPage();
  await reload.addInitScript(
    (entry) => (window.page = entry),
    base + 'reload.html',
  );
  await reload.goto(origin + '/');
  await reload.waitForFunction(
    (slow) => window.seen.aborted.includes(slow),
    base + 'slow.bin',
    { timeout: 8_000 },
  );
  assert.equal(await reload.evaluate(() => window.seen.setups), 1);
  await reload.close();
  console.log('ok - a document that replaces the one served ends its requests');

  // The page's newest assignment to an attribute wins over a slower
  // rewrite of an earlier one.
  const turns = await browser.newPage();
  await turns.addInitScript(
    (entry) => (window.page = entry),
    base + 'turns.html',
  );
  await turns.goto(origin + '/');
  await turns.waitForFunction(
    () => window.seen.messages.some((m) => m?.type === 'turns-armed'),
    null,
    { timeout: 10_000 },
  );
  await waitForEvent(
    () => pendingLate.length >= 1,
    'late',
    'the late image request never reached the host',
    10_000,
  );
  // A parser image is still pending. Its download must not hold up input.
  const body = turns.frameLocator('#frame').locator('body');
  const moved = await body.evaluate(async (node) => {
    const wheel = () => new WheelEvent('wheel', { bubbles: true, deltaY: 32 });
    // A synthetic wheel delivers the event without a native scroll.
    node.dispatchEvent(wheel());
    for (let i = 0; i < 6; i++) await new Promise(requestAnimationFrame);
    return scrollY;
  });
  assert.equal(moved, 32);
  flushLate();
  await turns.waitForFunction(
    () => window.seen.messages.some((m) => m?.type === 'turns'),
    null,
    { timeout: 10_000 },
  );
  assert.deepEqual(
    (await turns.evaluate(() => window.seen.messages)).find(
      (m) => m?.type === 'turns',
    ).report,
    { replaced: true, removed: false },
  );
  await turns.close();
  console.log('ok - the newest assignment to an attribute wins');

  // A request the page gives up on stops in the app too, and frees its
  // place there: by abort, by timeout, and from a frame inside the page.
  const given = await browser.newPage();
  await given.addInitScript(
    (entry) => (window.page = entry),
    base + 'xhr.html',
  );
  await given.goto(origin + '/');
  await given.waitForFunction(
    () => window.seen.messages.some((m) => m?.type === 'xhr'),
    null,
    { timeout: 8_000 },
  );
  const gave = await given.evaluate(() => window.seen);
  assert.deepEqual(gave.messages.find((m) => m?.type === 'xhr').report, {
    abort: {
      events: ['readystatechange 4', 'abort 4', 'loadend 4'],
      state: 0,
      status: 0,
      again: 'InvalidStateError',
    },
    timeout: {
      events: ['readystatechange 4', 'timeout 4', 'loadend 4'],
      state: 4,
      status: 0,
      timeout: 300,
      quick: true,
    },
    twice: 'InvalidStateError',
    fetch: 'AbortError',
    child: 'AbortError',
  });
  await given.waitForFunction(
    (wanted) => wanted.every((path) => window.seen.aborted.includes(path)),
    ['abort', 'timeout', 'fetch', 'nested'].map(
      (one) => `${base}slow.bin?${one}`,
    ),
    { timeout: 8_000 },
  );
  assert.equal(
    gave.asks.filter((ask) => ask.endsWith('data.json?twice')).length,
    1,
  );
  await given.close();
  console.log('ok - a request the page gives up on stops in the app');

  // Past its cache's limits the document refuses a file cleanly, and a file
  // it already holds still loads.
  for (const limits of [
    { entries: 2, bytes: 1 << 20 },
    { entries: 100, bytes: png.length * 2 },
  ]) {
    cacheLimits = limits;
    const small = await browser.newPage();
    await small.addInitScript(
      (entry) => (window.page = entry),
      base + 'limits.html',
    );
    await small.goto(origin + '/');
    await small.waitForFunction(
      () => window.seen.messages.some((m) => m?.type === 'limits'),
      null,
      { timeout: 15_000 },
    );
    const { report: kept } = (
      await small.evaluate(() => window.seen.messages)
    ).find((m) => m?.type === 'limits');
    assert.deepEqual(
      kept,
      { first: 1, second: 1, third: 0, again: 1 },
      JSON.stringify(limits),
    );
    await small.close();
  }
  cacheLimits = null;
  console.log(
    'ok - past its limits the document refuses a file and keeps the rest',
  );

  // Opened outside a sandboxed frame, the document must do nothing.
  const alone = await browser.newPage();
  const requests = [];
  alone.on('request', (request) => requests.push(request.url()));
  await alone.goto(origin + shell);
  assert.equal(await alone.evaluate(() => window.origin), 'null');
  assert.equal(requests.length, 1);
  console.log('ok - the document alone is sandboxed by its header and idle');
} finally {
  flushLate();
  for (const res of pendingSlow) res.destroy();
  pendingSlow.clear();
  await browser.close();
  host.close();
}
