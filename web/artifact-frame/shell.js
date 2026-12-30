// The artifact document: shows an artifact's page in a browser that reached
// its daemon by pairing. `albedo web` serves artifact pages itself, from
// /frame/. A static site has no server to do that, so the app frames this
// document, sandboxed, and answers its requests for the artifact's files over
// the paired connection (extensions/artifacts/README.md).
//
// The web build bundles this file with its module lexer into one classic
// script and writes it inline into `artifact-frame/index.html`
// (vite.config.ts). A frame inside the page loads that same script again, so
// it keeps no other dependency and loads nothing else.
//
// The page's own addresses mean nothing here: this document's address is the
// site's, not the artifact's. So every way a page names one of its files is
// answered from the app instead: markup, attributes set later, stylesheets,
// module imports, fetch and XMLHttpRequest.
//
// What the page can reach. The page's script runs in this document's realm,
// after this script. It can read and replace every global and every
// prototype, read and change the DOM, including a frame's `srcdoc` and other
// attributes, and post messages to the app and to its own frames. A frame
// inside the page is sandboxed, so its document is cross-origin to this one,
// and the page cannot reach into it.
//
// What it must not gain: the port this document holds to the app, a port
// that serves a document this script did not set up, or a way to make this
// script act for it beyond reading this artifact's own files, which the page
// may already do. The app's `frameRequest` (web/src/lib/artifact-frame.ts)
// still limits every request on any port to the artifact's own files and
// saves. That check is the outer bound. What this script guards is who holds
// a port.
//
// So every built-in this script calls once the page may have run is kept
// below, before the page exists, and called through `uncurry`, never through
// a prototype or `call` the page can replace. Each call that hands a port or
// decides who gets one uses only these. The rest, such as `URL` and the
// string methods that resolve a page's references, only shapes requests that
// the app checks, so a page that breaks them breaks its own preview.
import { init as lexer, parse } from 'es-module-lexer/minimal/js';

/** `uncurry(f)(self, ...args)` calls `f` on `self` with no lookup. */
const uncurry = Function.prototype.bind.bind(Function.prototype.call);
const own = Object.getOwnPropertyDescriptor;
const getter = (prototype, name) => uncurry(own(prototype, name).get);
const setter = (prototype, name) => uncurry(own(prototype, name).set);

const SafeMap = Map;
const SafeWeakMap = WeakMap;
const SafeSet = Set;
const SafePromise = Promise;
const SafeChannel = MessageChannel;
const Bytes = Uint8Array;
const mapGet = uncurry(Map.prototype.get);
const mapSet = uncurry(Map.prototype.set);
const mapHas = uncurry(Map.prototype.has);
const mapDelete = uncurry(Map.prototype.delete);
const mapEach = uncurry(Map.prototype.forEach);
const mapSize = getter(Map.prototype, 'size');
const weakGet = uncurry(WeakMap.prototype.get);
const weakSet = uncurry(WeakMap.prototype.set);
const weakDelete = uncurry(WeakMap.prototype.delete);
const setAdd = uncurry(Set.prototype.add);
const setHas = uncurry(Set.prototype.has);
const setDelete = uncurry(Set.prototype.delete);
const setSize = getter(Set.prototype, 'size');
const portPost = uncurry(MessagePort.prototype.postMessage);
const portClose = uncurry(MessagePort.prototype.close);
const portOnMessage = setter(MessagePort.prototype, 'onmessage');
const channelPort1 = getter(MessageChannel.prototype, 'port1');
const channelPort2 = getter(MessageChannel.prototype, 'port2');
const eventData = getter(MessageEvent.prototype, 'data');
const eventSource = getter(MessageEvent.prototype, 'source');
const eventPorts = getter(MessageEvent.prototype, 'ports');
const listen = uncurry(EventTarget.prototype.addEventListener);
const setAttribute = uncurry(Element.prototype.setAttribute);
const removeAttribute = uncurry(Element.prototype.removeAttribute);
const getAttribute = uncurry(Element.prototype.getAttribute);
const hasAttribute = uncurry(Element.prototype.hasAttribute);
const matches = uncurry(Element.prototype.matches);
const isConnected = getter(Node.prototype, 'isConnected');
const randomValues = uncurry(Crypto.prototype.getRandomValues);
const CRYPTO = crypto;
const createObjectURL = URL.createObjectURL;
const revokeObjectURL = URL.revokeObjectURL;
const reflectApply = Reflect.apply;
const defineProperty = Object.defineProperty;
const hasOwn = Object.hasOwn;
const ITERATOR = Symbol.iterator;
const WINDOW = window;
const PARENT = window.parent;
/** The window inside a frame element, for each kind of frame. */
const frameWindows = [HTMLIFrameElement, globalThis.HTMLFrameElement]
  .filter(Boolean)
  .map((kind) => getter(kind.prototype, 'contentWindow'));

/**
 * The window in a frame element, or undefined for any other element. The
 * browser's own check of the element's kind decides, not a selector.
 */
function windowOf(element) {
  for (let at = 0; at < frameWindows.length; at++) {
    try {
      return frameWindows[at](element);
    } catch {
      // Not this kind of frame.
    }
  }
  return undefined;
}

/**
 * A transfer list holding one port, read without the page's array or
 * iterator methods, which would otherwise see the port go by.
 */
function only(item) {
  let given = false;
  return {
    [ITERATOR]: () => ({
      next: () =>
        given
          ? { done: true, value: undefined }
          : ((given = true), { done: false, value: item }),
    }),
  };
}

// This script's own text, which a frame inside the page runs as well.
const SOURCE = document.currentScript?.textContent ?? '';
// The token on this script when the shell of a page wrote this document
// into a frame inside that page, or undefined when the app loaded it.
const NESTED = document.currentScript?.dataset.albedoSetup;
// The one-use token this document shows its parent to be served: the one on
// the script, or the one the app put after `#` in the address.
const TOKEN = NESTED ?? location.hash.slice(1);

const HEX = '0123456789abcdef';
/** A token no other document can guess. */
function fresh() {
  const bytes = randomValues(CRYPTO, new Bytes(16));
  let token = '';
  for (let at = 0; at < 16; at++)
    token += HEX[bytes[at] >> 4] + HEX[bytes[at] & 15];
  return token;
}

// The canvas cannot observe wheel events inside this document. As in
// Canvas.svelte, give native scrolling four frames before recovering a
// gesture that delivered pixel deltas without moving the scroll box.
function watchScroll() {
  let gesture;
  let last = -Infinity;
  listen(
    WINDOW,
    'wheel',
    (event) => {
      const { deltaY, deltaX, timeStamp } = event;
      if (
        event.ctrlKey ||
        event.metaKey ||
        event.shiftKey ||
        event.altKey ||
        event.defaultPrevented ||
        event.deltaMode !== 0 ||
        !deltaY ||
        Math.abs(deltaX) > Math.abs(deltaY)
      )
        return;
      if (timeStamp - last > 140) gesture = null;
      last = timeStamp;
      if (!gesture) {
        const root = document.scrollingElement;
        const box = event.composedPath().find((node) => {
          if (
            !(node instanceof HTMLElement) ||
            node.scrollHeight <= node.clientHeight
          )
            return false;
          const overflow = getComputedStyle(node).overflowY;
          if (
            node === root
              ? /hidden|clip/.test(overflow)
              : !/auto|scroll/.test(overflow)
          )
            return false;
          return deltaY < 0
            ? node.scrollTop > 0
            : node.scrollTop + node.clientHeight < node.scrollHeight - 1;
        });
        if (!box) return;
        gesture = { box, top: box.scrollTop, delta: 0, probing: false };
      }
      const current = gesture;
      if (current.stalled && event.cancelable) {
        event.preventDefault();
        current.box.scrollTop += deltaY;
        return;
      }
      if (current.box.scrollTop !== current.top) return;
      current.delta += deltaY;
      if (current.probing || Math.abs(current.delta) < 8) return;
      current.probing = true;
      function check(left) {
        if (current !== gesture || current.box.scrollTop !== current.top)
          return;
        if (left > 1) return requestAnimationFrame(() => check(left - 1));
        current.box.scrollTop += current.delta;
        current.stalled = true;
        current.probing = false;
        current.top = current.box.scrollTop;
        current.delta = 0;
      }
      requestAnimationFrame(() => check(4));
    },
    { passive: false },
  );
}

function shell() {
  'use strict';
  // The sandbox gives this document an origin of its own. Without it the
  // artifact would run as the app, so do nothing.
  if (window.origin !== 'null' || PARENT === WINDOW || !TOKEN) return;

  // A made-up origin to resolve the artifact's references against.
  const ORIGIN = 'https://artifact.invalid';
  // Where the browser resolves this document's relative addresses.
  const HOST = new URL('.', document.baseURI);
  /** The attributes that name a file to load. */
  const NAMES = ['src', 'href', 'poster', 'data', 'srcset'];
  const IMAGE = 'data-albedo-image';
  const SELECTOR =
    NAMES.map((name) => `[${name}]`).join(',') + `,img[${IMAGE}]`;
  const calls = new SafeMap();
  let port;
  let count = 0;
  /** `/frame/{id}.{key}/`: every file of this artifact is below it. */
  let root = '';
  /** The folder of the page shown, which its relative references start from. */
  let folder = '';

  /**
   * Sends one request to the app and calls `done` with its reply. It takes
   * no promise, so a page that breaks promises cannot stop a reply that a
   * frame inside it waits for.
   */
  function request(method, path, body, done) {
    const id = ++count;
    mapSet(calls, id, done);
    portPost(port, { id, method, path, body });
    return id;
  }
  const ask = (method, path, body) =>
    new SafePromise((resolve) => request(method, path, body, resolve));
  /**
   * Gives up on a request: its reply is dropped here, and the app stops it
   * and frees its place in the queue.
   */
  function cancel(id) {
    if (mapDelete(calls, id)) portPost(port, { cancel: id });
  }

  /** The artifact file a reference names, or null for any other address. */
  function artifactPath(reference, from = folder) {
    if (typeof reference !== 'string' || !reference) return null;
    if (reference.startsWith('#')) return null;
    let url;
    try {
      if (!/^[a-z][a-z0-9+.-]*:/i.test(reference)) {
        url = new URL(reference, ORIGIN + from);
      } else {
        // An address the page built from this document's own, such as
        // `new URL('./x', location.href)`.
        const built = new URL(reference);
        if (
          built.origin !== HOST.origin ||
          !built.pathname.startsWith(HOST.pathname)
        )
          return null;
        const rest = built.pathname.slice(HOST.pathname.length);
        url = built.pathname.startsWith(root)
          ? new URL(built.pathname + built.search, ORIGIN)
          : new URL(rest + built.search, ORIGIN + from);
      }
    } catch {
      return null;
    }
    if (url.origin !== ORIGIN || !url.pathname.startsWith(root)) return null;
    return url.pathname + url.search;
  }

  const folderOf = (path) => path.replace(/[^/]*(\?.*)?$/, '');
  const text = (reply) => new TextDecoder().decode(reply.body);

  // Each file is fetched once and kept as an address this document can load.
  // The page may still use any address it was given, so none is let go
  // while the document lives, and past these limits a file is refused
  // instead. A version holds up to 2,000 files and 64 MiB, and a file can be
  // kept both as itself and rewritten as a stylesheet or module, so a page
  // that loads all of its files fits.
  const CACHE = { entries: 4096, bytes: 128 * 1024 * 1024 };
  const loads = new SafeMap();
  let kept = 0;
  const addresses = [];
  function once(kind, path, make) {
    const key = kind + ' ' + path;
    if (!mapHas(loads, key)) {
      if (mapSize(loads) >= CACHE.entries) return SafePromise.resolve(null);
      mapSet(loads, key, make());
    }
    return mapGet(loads, key);
  }
  /** A blob address for bytes this document keeps, or null past the limit. */
  function address(body, type) {
    const size = typeof body === 'string' ? body.length * 3 : body.byteLength;
    if (kept + size > CACHE.bytes) return null;
    kept += size;
    const url = createObjectURL(new Blob([body], { type }));
    addresses.push(url);
    return url;
  }

  function fileUrl(path) {
    return once('file', path, async () => {
      const reply = await ask('GET', path);
      return reply.status === 200 ? address(reply.body, reply.type) : null;
    });
  }

  // An @import of a quoted address or of url(), and any other url() around
  // a quoted or bare address, in any letter case, as CSS reads them.
  const STYLE_REFERENCES =
    /@import\s+(?:url\(\s*(?:"([^"]*)"|'([^']*)'|([^'")\s]+))\s*\)|"([^"]*)"|'([^']*)')|url\(\s*(?:"([^"]*)"|'([^']*)'|([^'")\s]+))\s*\)/gi;

  /**
   * Which file waits for which, for files that get their address only once
   * the files they import have theirs. An import that closes a cycle would
   * wait for itself, so `depend` refuses it.
   */
  const waits = new SafeMap();
  function reaches(from, to, seen = new SafeSet()) {
    if (from === to) return true;
    if (setHas(seen, from)) return false;
    setAdd(seen, from);
    for (const next of mapGet(waits, from) ?? [])
      if (reaches(next, to, seen)) return true;
    return false;
  }
  /** Records that `file` waits for `on`, or false when that would be a cycle. */
  function depend(file, on) {
    if (reaches(on, file)) return false;
    if (!mapHas(waits, file)) mapSet(waits, file, new SafeSet());
    setAdd(mapGet(waits, file), on);
    return true;
  }

  /**
   * Stylesheet text with the artifact files it names loaded. `sheet` is the
   * file the text came from, or null for a style element or attribute.
   */
  async function styles(source, from, sheet = null) {
    const found = [...source.matchAll(STYLE_REFERENCES)];
    const loaded = await Promise.all(
      found.map((match) => {
        const imported = match.slice(1, 6).find((one) => one !== undefined);
        const path = artifactPath(
          imported ?? match.slice(6).find((one) => one !== undefined),
          from,
        );
        if (!path) return null;
        if (imported === undefined) return fileUrl(path);
        // The browser ignores an import that closes a cycle. So does this.
        if (sheet && !depend('style ' + sheet, 'style ' + path)) return null;
        return stylesheetUrl(path);
      }),
    );
    let at = 0;
    return source.replace(STYLE_REFERENCES, (whole) => {
      const url = loaded[at++];
      if (!url) return whole;
      return whole.startsWith('@') ? `@import url("${url}")` : `url("${url}")`;
    });
  }

  function stylesheetUrl(path) {
    return once('style', path, async () => {
      const reply = await ask('GET', path);
      if (reply.status !== 200) return null;
      return address(
        await styles(text(reply), folderOf(path), path),
        'text/css',
      );
    });
  }

  // Modules. A module's blob address exists only once its text is final, so
  // a module whose text names another module's blob address waits for that
  // one, and two modules that import each other could never both be made.
  // Instead each module names the others by a made-up address of its own
  // file, and an import map, written into the page before any module runs,
  // sends each made-up address to that module's blob. A module's text is
  // then final before those it imports are loaded, so modules may import
  // each other in any order, in a cycle too.
  //
  // A page can have only one import map in some browsers, and a map cannot
  // change once modules use it. A module first loaded after the page was
  // written is not in it, so its text names the blob addresses of the modules
  // it imports that the map lacks. Those it waits for, and an import that
  // would close a cycle among them is left as written and fails to load.

  /** The made-up address a module is imported by. */
  const moduleKey = (path) => ORIGIN + path.replaceAll("'", '%27');
  /** Each module path the page's import map names, with its blob address. */
  const mapped = new SafeMap();
  /** Whether the page and its import map are written. */
  let written = false;
  /** Modules loading before the page is written, which it waits for. */
  const early = new SafeSet();

  /** A specifier that names a file rather than a name an import map gives. */
  const named = (specifier) =>
    /^\.{0,2}\//.test(specifier) || /^[a-z][a-z0-9+.-]*:/i.test(specifier);

  /**
   * Module text with the artifact files it imports loaded. `module` is the
   * file the text came from, or null for a module in the page.
   */
  async function modules(source, from, module = null) {
    let imports;
    try {
      [imports] = parse(source);
    } catch {
      // The browser reports the syntax error when it runs the module.
      return source;
    }
    const edits = await Promise.all(
      imports.map(async (entry) => {
        // `import.meta`, and an import whose specifier is computed.
        if (entry.d === -2 || entry.n === undefined || !named(entry.n))
          return null;
        const path = artifactPath(entry.n, from);
        if (!path) return null;
        let target;
        if (entry.a !== -1) {
          // An import with attributes reads a file that imports nothing:
          // a stylesheet for `type: 'css'`, the file itself otherwise.
          // The key may be written bare or quoted: `type`, 'type', "type".
          const css = /(?:\btype|(['"])type\1)\s*:\s*(['"])css\2/.test(
            source.slice(entry.a, entry.se),
          );
          target = await (css ? stylesheetUrl(path) : fileUrl(path));
        } else if (!written || mapHas(mapped, path)) {
          void moduleUrl(path);
          target = moduleKey(path);
        } else {
          if (module && !depend('module ' + module, 'module ' + path))
            return null;
          target = await moduleUrl(path);
        }
        if (!target) return null;
        // A dynamic import's range holds the quotes of its string.
        const replacement = entry.d === -1 ? target : JSON.stringify(target);
        return [entry.s, entry.e, replacement];
      }),
    );
    let result = source;
    for (const edit of edits.filter(Boolean).reverse())
      result = result.slice(0, edit[0]) + edit[2] + result.slice(edit[1]);
    return result;
  }

  function moduleUrl(path) {
    return once('module', path, () => {
      const made = (async () => {
        const reply = await ask('GET', path);
        if (reply.status !== 200) return null;
        const source = await modules(text(reply), folderOf(path), path);
        return address(source, 'text/javascript');
      })();
      if (!written) {
        setAdd(early, made);
        made.finally(() => setDelete(early, made));
      }
      return made;
    });
  }

  /**
   * The page's import map: each module loaded so far under its made-up
   * address, and the page's own maps, whose entries that name its files point
   * at their blob addresses. Removes the page's own maps from `parsed`,
   * since some browsers take only the first map of a page.
   */
  /** Whether a value of an import map is a JSON object. */
  const isMap = (value) =>
    value !== null && typeof value === 'object' && !Array.isArray(value);

  /**
   * An import map key as the browser compares it: an address resolved
   * against the document's, or a bare name as written. Null for a key the
   * browser ignores.
   */
  function keyOf(key) {
    if (key === '') return null;
    try {
      return /^\.{0,2}\//.test(key)
        ? new URL(key, document.baseURI).href
        : new URL(key).href;
    } catch {
      return /^\.{0,2}\//.test(key) ? null : key;
    }
  }

  /**
   * Adds a map's entries under their keys as the browser compares them. In
   * one map a later key wins, as the browser reads it. Between maps the
   * first wins, as a browser that takes several merges them.
   */
  function merge(into, entries, value = (target) => target) {
    const found = {};
    for (const [key, target] of Object.entries(isMap(entries) ? entries : {})) {
      const normal = keyOf(key);
      if (normal !== null) found[normal] = target;
    }
    for (const [key, target] of Object.entries(found))
      if (!Object.hasOwn(into, key)) into[key] = value(target);
  }

  async function importMap(parsed) {
    const imports = {};
    const scopes = {};
    const integrity = {};
    for (const element of parsed.querySelectorAll(
      'script[type="importmap" i]',
    )) {
      element.remove();
      let own;
      try {
        own = JSON.parse(element.textContent);
      } catch {
        continue;
      }
      // A map that is not an object maps nothing.
      if (!isMap(own)) continue;
      merge(imports, own.imports);
      // A scope names the address of a module that imports. The page's own
      // modules have blob addresses, so a scope of the page's folders
      // never applies.
      const kept = {};
      for (const [prefix, entries] of Object.entries(
        isMap(own.scopes) ? own.scopes : {},
      ))
        if (!artifactPath(prefix)) kept[prefix] = entries;
      merge(scopes, kept, (entries) => {
        const out = {};
        merge(out, entries);
        return out;
      });
      merge(integrity, own.integrity);
    }
    // Entries that name the artifact's files point at their blob addresses.
    const targets = async (entries) => {
      for (const [name, target] of Object.entries(entries)) {
        const path = typeof target === 'string' && artifactPath(target);
        if (path) entries[name] = (await moduleUrl(path)) ?? target;
      }
    };
    await targets(imports);
    for (const entries of Object.values(scopes)) await targets(entries);
    while (setSize(early)) await SafePromise.all([...early]);
    for (const [key, made] of loads)
      if (key.startsWith('module ')) {
        const url = await made;
        if (url) mapSet(mapped, key.slice('module '.length), url);
      }
    // The made-up address of each module is this document's own: an entry
    // of the page's for the same address, however spelled, gives way.
    for (const [path, url] of mapped) {
      const key = keyOf(moduleKey(path));
      delete imports[key];
      imports[key] = url;
    }
    if (!Object.keys(imports).length && !Object.keys(scopes).length) return;
    const map = parsed.createElement('script');
    map.type = 'importmap';
    map.textContent = JSON.stringify({ imports, scopes, integrity });
    parsed.head.prepend(map);
  }

  /**
   * Where each candidate's address lies in a `srcset` value, as [start, end]
   * offsets. It follows the HTML grammar: an address runs to the next
   * whitespace and may hold commas, a comma that ends it is not part of it,
   * and a comma ends a candidate's descriptors outside parentheses.
   */
  function srcset(value) {
    const found = [];
    const space = (at) => ' \t\n\f\r'.includes(value[at]);
    let at = 0;
    while (at < value.length) {
      while (at < value.length && (space(at) || value[at] === ',')) at++;
      if (at === value.length) break;
      const start = at;
      while (at < value.length && !space(at)) at++;
      let end = at;
      while (end > start && value[end - 1] === ',') end--;
      if (end > start) found.push([start, end]);
      // An address that ended in a comma has no descriptors.
      if (end < at) continue;
      let inside = false;
      for (; at < value.length; at++) {
        if (value[at] === '(') inside = true;
        else if (value[at] === ')') inside = false;
        else if (value[at] === ',' && !inside) break;
      }
    }
    return found;
  }

  /** A `srcset` value with each artifact file it names loaded. */
  async function candidates(value) {
    const ranges = srcset(value);
    const urls = await Promise.all(
      ranges.map(([start, end]) => {
        const path = artifactPath(value.slice(start, end));
        return path ? fileUrl(path) : null;
      }),
    );
    let written = value;
    for (let index = ranges.length - 1; index >= 0; index--) {
      const [start, end] = ranges[index];
      if (urls[index])
        written = written.slice(0, start) + urls[index] + written.slice(end);
    }
    return written;
  }

  // Frames inside the page. A frame inside the page shows another file of
  // the artifact with this same script, and this document answers its
  // requests as the app answers this one. Each such frame gets one setup.
  //
  // The setup belongs to the frame element this script prepared, and to the
  // document it wrote there. A frame keeps its window when it navigates, so
  // the window alone does not name a document. The document is named by a
  // token in its `srcdoc`, which documents in other frames cannot read: a
  // sandboxed frame is cross-origin to this document and to its siblings.
  // The page's own script can read the token, so the token only tells the
  // documents this script wrote from the others. A ready message is
  // answered only when it comes from the window of the element that holds
  // the setup, carries that setup's token, and the setup has not been used.
  // This document then makes a channel, keeps one end, and posts the other
  // to that window alone, so the port never passes through the page's
  // listeners. Any later ready message from that frame means another
  // document is there, and its port is closed, not handed on.
  //
  // So a document in another frame that replays the token gets nothing: it
  // is not that element's window. A document that comes to be in the frame
  // after the one served gets nothing: the setup is used. The page's script
  // cannot take the port from this script, which calls only the built-ins
  // kept above. What the page can still do is navigate the frame itself,
  // with the token, before the document this script wrote arrives there.
  // That document then gets a port that reads this artifact's files, which
  // the page can do already.
  //
  // Load events cannot mark a new document: a browser fires one for the
  // first empty document of a frame and again when a document writes
  // itself, as this one does.

  /** Each frame's setup: its token, its page, and its port once given. */
  const setups = new SafeMap();
  /**
   * The page each frame in the page's markup is to show, by its token. That
   * frame is a new element once the page is written, so its setup is bound
   * when the written element appears.
   */
  const unbound = new SafeMap();
  /** The attribute that marks such a frame, with its token. */
  const LATER = 'data-albedo-setup';

  /** Closes a frame's setup, and the port of the document it served. */
  function retire(frame) {
    const setup = mapGet(setups, frame);
    if (!setup) return;
    mapDelete(setups, frame);
    if (setup.port) portClose(setup.port);
  }

  /** Writes this script into a frame, with a fresh token, which it returns. */
  function write(frame) {
    const token = fresh();
    removeAttribute(frame, 'src');
    setAttribute(
      frame,
      'srcdoc',
      `<!doctype html><script data-albedo-setup="${token}">${SOURCE}<\/script>`,
    );
    return token;
  }

  /** A frame that shows another file of the artifact, as this document does. */
  function nest(frame, path) {
    retire(frame);
    mapSet(setups, frame, { token: write(frame), path, port: null });
  }

  /** The newest assignment the page made to each element's attributes. */
  const assigned = new SafeWeakMap();
  /** Records a new assignment to an attribute, which earlier ones yield to. */
  function claim(element, name) {
    const names = weakGet(assigned, element) ?? new SafeMap();
    weakSet(assigned, element, names);
    const turn = {};
    mapSet(names, name, turn);
    return turn;
  }

  /**
   * Loads the artifact file an attribute names and points the attribute at
   * it. False when the value names something else, which the browser loads
   * itself.
   *
   * The page's own assignment (`explicit`) installs its result. A change
   * seen afterwards, such as markup added later or the result of an earlier
   * rewrite, is only reconciled: the attribute is written when the result
   * differs from it and it still holds the value that was rewritten. A
   * `srcset` with a missing candidate keeps that candidate, so writing it
   * back regardless would be seen as another change, without end.
   */
  function point(element, name, value, explicit) {
    if (!NAMES.includes(name)) return false;
    // The page's own assignment starts a new turn, so a slower rewrite of
    // an earlier value never overwrites it, even a value the browser loads
    // itself.
    const turn = explicit ? claim(element, name) : null;
    if (typeof value !== 'string') return false;
    // A link goes somewhere when followed. It loads nothing now.
    if (matches(element, 'a, area')) return false;
    let result;
    if (name === 'srcset') {
      if (
        !srcset(value).some(([start, end]) =>
          artifactPath(value.slice(start, end)),
        )
      )
        return false;
      result = candidates(value);
    } else {
      const path = artifactPath(value);
      if (!path) return false;
      if (windowOf(element) !== undefined) {
        nest(element, path);
        return true;
      }
      result = loader(element)(path);
    }
    result.then((written) => {
      // A file that is missing or refused fails to load, as it would from a
      // server, so the page hears of it.
      if (written == null && explicit) written = 'about:invalid';
      if (written == null) return;
      if (explicit) {
        // A later assignment to the same attribute wins.
        if (mapGet(weakGet(assigned, element), name) === turn)
          setAttribute(element, name, written);
        return;
      }
      const now = getAttribute(element, name);
      if (now === value && written !== now)
        setAttribute(element, name, written);
    });
    return true;
  }

  /** How to load the file an element names, by what the element is. */
  function loader(element) {
    if (matches(element, 'link[rel~="stylesheet" i]')) return stylesheetUrl;
    if (
      matches(element, 'script[type="module" i], link[rel~="modulepreload" i]')
    )
      return moduleUrl;
    return fileUrl;
  }

  /** Points every reference in a piece of markup at its file. */
  function pointAll(scope) {
    const elements = [
      ...(matches(scope, SELECTOR) ? [scope] : []),
      ...scope.querySelectorAll(SELECTOR),
    ];
    for (const element of elements) {
      const image = getAttribute(element, IMAGE);
      if (image !== null && matches(element, 'img')) {
        removeAttribute(element, IMAGE);
        if (
          !weakGet(assigned, element)?.has('src') &&
          !hasAttribute(element, 'src')
        )
          point(element, 'src', image, true);
      }
      for (const name of NAMES)
        if (hasAttribute(element, name))
          point(element, name, getAttribute(element, name), false);
    }
    // A frame from the page's markup, now the element in place. Its
    // document cannot have announced itself yet: that takes a task, and
    // this runs before the task that wrote the frame ends.
    const frames = [
      ...(matches(scope, `[${LATER}]`) ? [scope] : []),
      ...scope.querySelectorAll(`[${LATER}]`),
    ];
    for (const frame of frames) {
      const token = getAttribute(frame, LATER);
      removeAttribute(frame, LATER);
      const path = mapGet(unbound, token);
      if (path === undefined || windowOf(frame) === undefined) continue;
      mapDelete(unbound, token);
      retire(frame);
      mapSet(setups, frame, { token, path, port: null });
    }
  }

  // A page also names files after it loads: `image.src = './x.png'`.
  Element.prototype.setAttribute = function (name, value) {
    if (point(this, String(name).toLowerCase(), String(value), true)) return;
    return setAttribute(this, name, value);
  };
  Element.prototype.removeAttribute = function (name) {
    const lower = String(name).toLowerCase();
    if (NAMES.includes(lower)) claim(this, lower);
    return removeAttribute(this, name);
  };
  for (const key of Object.getOwnPropertyNames(window)) {
    if (!/^(HTML|SVG)\w*Element$/.test(key)) continue;
    const prototype = window[key]?.prototype;
    if (!prototype) continue;
    for (const name of NAMES) {
      const property = own(prototype, name);
      if (!property?.set) continue;
      const set = uncurry(property.set);
      defineProperty(prototype, name, {
        ...property,
        set(value) {
          if (!point(this, name, String(value), true)) set(this, value);
        },
      });
    }
  }

  /**
   * Sends a request the page made for one of its files through the app, the
   * same for fetch and XMLHttpRequest. `sent` is any body either one takes.
   */
  async function forward(method, path, sent, turn = {}) {
    const body =
      sent == null || method === 'GET' || method === 'HEAD'
        ? undefined
        : await (sent instanceof Request
            ? sent.arrayBuffer()
            : new Response(sent).arrayBuffer());
    if (turn.stopped) return new SafePromise(() => {});
    const reply = await new SafePromise((resolve) => {
      turn.id = request(method, path, body, resolve);
    });
    // A reply to these has no body, whatever the bytes say: null.
    const empty = [204, 205, 304].includes(reply.status) || method === 'HEAD';
    return empty ? { ...reply, body: null } : reply;
  }
  /** Stops a request `forward` sent or is about to send. */
  function stop(turn) {
    turn.stopped = true;
    if (turn.id !== undefined) cancel(turn.id);
  }

  const nativeFetch = window.fetch.bind(window);
  window.fetch = async (input, init = {}) => {
    const given = input instanceof Request ? input : null;
    const path = artifactPath(given ? given.url : String(input));
    if (!path) return nativeFetch(input, init);
    const method = String(init.method ?? given?.method ?? 'GET').toUpperCase();
    const sent = init.body ?? (given && method !== 'GET' ? given : null);
    // An abort reaches the app, which stops the request.
    const signal = init.signal ?? given?.signal;
    signal?.throwIfAborted();
    const turn = {};
    const aborted = new SafePromise((_, fail) =>
      signal?.addEventListener(
        'abort',
        () => {
          stop(turn);
          fail(signal.reason);
        },
        { once: true },
      ),
    );
    const reply = await SafePromise.race([
      forward(method, path, sent, turn),
      aborted,
    ]);
    return new Response(reply.body, {
      status: reply.status,
      headers: { 'content-type': reply.type },
    });
  };

  // An XMLHttpRequest for one of the page's files goes through `forward`
  // too. The reply's bytes are then loaded from a blob by the browser's own
  // request, so the page's response type, events, and progress behave as
  // usual. The reply's status and headers stand in for the blob's.
  const XHR = XMLHttpRequest.prototype;
  const open = uncurry(XHR.open);
  const send = uncurry(XHR.send);
  const abort = uncurry(XHR.abort);
  const readyState = getter(XHR, 'readyState');
  const timeout = own(XHR, 'timeout');
  const timeoutOf = uncurry(timeout.get);
  const setTimeoutOf = uncurry(timeout.set);
  /** The page's own method and file for a request it opened. */
  const opened = new SafeWeakMap();
  /**
   * Each request between `send()` and the app's reply: the turn that sent
   * it, its timer, and the state the page sees, which the browser's own
   * request, opened on nothing yet, does not hold.
   */
  const waiting = new SafeWeakMap();
  /** The state a request ended in before the browser sent it, by `abort` or `timeout`. */
  const ended = new SafeWeakMap();
  /** The reply each request is showing. */
  const replied = new SafeWeakMap();
  /** The timeout the page set on each request. */
  const timeouts = new SafeWeakMap();
  /** Stops a request that waits for the app. */
  function drop(xhr) {
    const turn = weakGet(waiting, xhr);
    if (!turn) return false;
    weakDelete(waiting, xhr);
    clearTimeout(turn.timer);
    stop(turn);
    return true;
  }
  /**
   * Ends a request that waits for the app, as the browser ends one with an
   * error: done, with readystatechange, the event, and loadend, and then
   * in `after` state.
   */
  function fail(xhr, type, after) {
    drop(xhr);
    weakSet(ended, xhr, 4);
    xhr.dispatchEvent(new Event('readystatechange'));
    xhr.dispatchEvent(new ProgressEvent(type));
    xhr.dispatchEvent(new ProgressEvent('loadend'));
    weakSet(ended, xhr, after);
  }
  XHR.open = function (method, url, ...rest) {
    drop(this);
    weakDelete(ended, this);
    weakDelete(replied, this);
    // A synchronous request cannot wait for the app, so it is left alone.
    const path = rest[0] === false ? null : artifactPath(String(url));
    weakSet(
      opened,
      this,
      path ? { method: String(method).toUpperCase(), path } : null,
    );
    // Opened now, so the page can set a response type before it sends.
    return reflectApply(open, undefined, [
      this,
      method,
      path ? 'data:,' : url,
      ...rest,
    ]);
  };
  XHR.send = function (body) {
    const sent = weakGet(opened, this);
    if (!sent) return send(this, body);
    // As the standard says: a request is sent once per `open`.
    if (
      weakGet(waiting, this) ||
      weakGet(replied, this) ||
      weakGet(ended, this) !== undefined
    )
      throw new DOMException(
        'the request was already sent',
        'InvalidStateError',
      );
    const turn = { timer: undefined };
    weakSet(waiting, this, turn);
    // The timeout runs from here, not from when the browser reads the reply.
    const started = performance.now();
    const limit = weakGet(timeouts, this) ?? 0;
    if (limit > 0)
      turn.timer = setTimeout(() => fail(this, 'timeout', 4), limit);
    forward(sent.method, sent.path, body, turn).then((reply) => {
      if (weakGet(waiting, this) !== turn) return;
      drop(this);
      // Let go once read, so it is not kept.
      const bytes = reply.body === null ? [] : [reply.body];
      const url = createObjectURL(new Blob(bytes, { type: reply.type }));
      open(this, 'GET', url, true);
      if (limit > 0)
        setTimeoutOf(this, Math.max(1, limit - (performance.now() - started)));
      weakSet(replied, this, reply);
      listen(this, 'loadend', () => revokeObjectURL(url), { once: true });
      send(this);
    });
  };
  XHR.abort = function () {
    if (!weakGet(waiting, this)) return abort(this);
    // The browser never sent it, so it would report nothing.
    abort(this);
    fail(this, 'abort', 0);
  };
  defineProperty(XHR, 'timeout', {
    ...timeout,
    get() {
      return weakGet(timeouts, this) ?? timeoutOf(this);
    },
    set(value) {
      setTimeoutOf(this, value);
      weakSet(timeouts, this, timeoutOf(this));
    },
  });
  defineProperty(XHR, 'readyState', {
    ...own(XHR, 'readyState'),
    get() {
      return weakGet(ended, this) ?? readyState(this);
    },
  });
  /** Replaces a reading of the request with the reply's, once it shows. */
  function stand(name, read) {
    const native = own(XHR, name);
    const kind = native.get ? 'get' : 'value';
    const original = native.get ?? native.value;
    defineProperty(XHR, name, {
      ...native,
      [kind]: function (...args) {
        const reply = weakGet(replied, this);
        const shown = reply && readyState(this) >= 2;
        return shown
          ? read(reply, ...args)
          : reflectApply(original, this, args);
      },
    });
  }
  stand('status', (reply) => reply.status);
  stand('statusText', () => '');
  stand('responseURL', () => '');
  stand('getResponseHeader', (reply, name) =>
    String(name).toLowerCase() === 'content-type' ? reply.type : null,
  );
  stand('getAllResponseHeaders', (reply) => `content-type: ${reply.type}\r\n`);

  /** A link to another page of the artifact asks for that page instead. */
  function follow(event) {
    if (event.defaultPrevented || event.button !== 0) return;
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey)
      return;
    const link = event.target?.closest?.('a[href], area[href]');
    if (!link || (link.target && link.target !== '_self')) return;
    const path = artifactPath(link.getAttribute('href'));
    if (!path) return;
    event.preventDefault();
    PARENT.postMessage({ type: 'albedo-artifact-open', path }, '*');
  }

  /** Answers a frame this page holds, the way the app answers this document. */
  function answer(event) {
    const source = eventSource(event);
    if (!source || source === WINDOW) return;
    let frame;
    mapEach(setups, (setup, element) => {
      if (windowOf(element) === source) frame = element;
      // A frame taken out of the page has no document to serve.
      else if (setup.port && !isConnected(element)) retire(element);
    });
    if (!frame) return;
    const setup = mapGet(setups, frame);
    const data = eventData(event);
    if (data?.type === 'albedo-artifact-open') {
      const path = artifactPath(data.path);
      if (path) nest(frame, path);
      return;
    }
    if (data?.type !== 'albedo-artifact-ready') return;
    // A document announces itself once, as it starts. One that comes after
    // the document served is another, so the port goes with the old one.
    if (setup.port) return retire(frame);
    if (typeof data.token !== 'string' || data.token !== setup.token) return;
    const channel = new SafeChannel();
    const reply = channelPort1(channel);
    setup.port = reply;
    /** The frame's request ids, each with the id this document asked by. */
    const ids = new SafeMap();
    portOnMessage(reply, (asked) => {
      const one = eventData(asked);
      if (hasOwn(one, 'cancel')) {
        const mine = mapGet(ids, one.cancel);
        if (mine === undefined) return;
        mapDelete(ids, one.cancel);
        return cancel(mine);
      }
      const mine = request(one.method, one.path, one.body, (answered) => {
        mapDelete(ids, one.id);
        portPost(reply, { ...answered, id: one.id }, only(answered.body));
      });
      mapSet(ids, one.id, mine);
    });
    try {
      source.postMessage(
        { type: 'albedo-artifact-port', nonce: data.nonce },
        '*',
        only(channelPort2(channel)),
      );
    } catch {
      return retire(frame);
    }
    portPost(reply, { type: 'albedo-artifact', page: setup.path });
  }

  /**
   * An entry that is not a page. The browser shows it as it shows any file
   * it is handed, so nothing here depends on what kind it is. What a browser
   * cannot show in place is offered as a download.
   */
  function showFile(page, reply) {
    const url = address(reply.body, reply.type);
    if (!url) {
      document.body.textContent = 'This page could not be loaded.';
      return;
    }
    const file = document.createElement('object');
    file.type = reply.type;
    file.style.cssText = 'max-width:100%;max-height:100%';
    const link = document.createElement('a');
    link.href = url;
    link.download = decodeURIComponent(page.split('?')[0].split('/').pop());
    link.textContent = 'download ' + link.download;
    file.append(link);
    file.addEventListener('load', () => (file.dataset.shown = ''));
    file.data = url;
    document.documentElement.style.height = '100%';
    document.body.style.cssText =
      'margin:0;height:100%;display:grid;place-items:center';
    document.body.append(file);
  }

  async function show(page) {
    const [reply] = await Promise.all([ask('GET', page), lexer()]);
    if (reply.status !== 200) {
      document.body.textContent = 'This page could not be loaded.';
      return;
    }
    if (!/^text\/html\b/i.test(reply.type)) return showFile(page, reply);
    const parsed = new DOMParser().parseFromString(text(reply), 'text/html');
    const jobs = [];
    // Scripts and stylesheets are in place before the page is written, so
    // they run and apply in the page's own order.
    for (const element of parsed.querySelectorAll(SELECTOR)) {
      if (matches(element, 'a, area')) continue;
      for (const name of NAMES) {
        if (!hasAttribute(element, name)) continue;
        const value = getAttribute(element, name);
        if (windowOf(element) !== undefined) {
          // Loads at once, and is set up once written, when it is the
          // element in the page. A frame set up later does not load in
          // every browser while the page is being written.
          const inner = artifactPath(value);
          if (!inner) continue;
          const token = write(element);
          mapSet(unbound, token, inner);
          setAttribute(element, LATER, token);
          continue;
        }
        if (name === 'srcset') {
          jobs.push(
            candidates(value).then((set) => setAttribute(element, name, set)),
          );
          continue;
        }
        const path = artifactPath(value);
        if (!path) continue;
        // Let the written document start images through pointAll. A long
        // gallery must not hold the text or scripts behind every image.
        if (
          name === 'src' &&
          matches(element, 'img:not([srcset])') &&
          !element.closest('picture')
        ) {
          setAttribute(element, IMAGE, value);
          removeAttribute(element, name);
          continue;
        }
        jobs.push(
          loader(element)(path).then((url) => {
            if (url) setAttribute(element, name, url);
          }),
        );
      }
    }
    for (const element of parsed.querySelectorAll('style'))
      jobs.push(
        styles(element.textContent, folder).then((source) => {
          element.textContent = source;
        }),
      );
    for (const element of parsed.querySelectorAll('[style*="url(" i]'))
      jobs.push(
        styles(getAttribute(element, 'style'), folder).then((source) =>
          setAttribute(element, 'style', source),
        ),
      );
    for (const element of parsed.querySelectorAll(
      'script[type="module" i]:not([src])',
    ))
      jobs.push(
        modules(element.textContent, folder).then((source) => {
          element.textContent = source;
        }),
      );
    await Promise.all(jobs);
    await importMap(parsed);
    written = true;
    const html =
      (parsed.doctype ? '<!doctype html>' : '') +
      parsed.documentElement.outerHTML;
    // Writing the page into this document runs its scripts in order, as a
    // load would. Opening the document drops its listeners, so they are
    // added after. What was set on the window above stays.
    document.open();
    listen(document, 'click', follow);
    // Before the page's own listeners, which run after it.
    listen(WINDOW, 'message', answer, true);
    listen(WINDOW, 'pagehide', () => {
      for (const url of addresses.splice(0)) revokeObjectURL(url);
    });
    new MutationObserver((records) => {
      for (const record of records) {
        if (record.type === 'attributes')
          point(
            record.target,
            record.attributeName,
            getAttribute(record.target, record.attributeName) ?? undefined,
            false,
          );
        for (const node of record.addedNodes)
          if (node.nodeType === Node.ELEMENT_NODE) pointAll(node);
      }
    }).observe(document, {
      subtree: true,
      childList: true,
      attributes: true,
      attributeFilter: NAMES,
    });
    document.write(html);
    document.close();
    watchScroll();
  }

  let page = null;
  function receive(event) {
    const data = eventData(event);
    if (page === null) {
      if (data?.type !== 'albedo-artifact') return;
      page = String(data.page);
      root = page.split('/').slice(0, 3).join('/') + '/';
      folder = folderOf(page);
      void show(page);
      return;
    }
    const done = mapGet(calls, data.id);
    mapDelete(calls, data.id);
    done?.(data);
  }

  if (NESTED === undefined) {
    // The app's frame: this document makes the channel and hands one end to
    // the app with its token, so what answers on it is the app that loaded
    // this document. Nothing of the page exists yet.
    const channel = new SafeChannel();
    port = channelPort1(channel);
    portOnMessage(port, receive);
    PARENT.postMessage({ type: 'albedo-artifact-ready', token: TOKEN }, '*', [
      channelPort2(channel),
    ]);
    return;
  }
  // A frame inside a page: the shell there makes the channel and posts one
  // end here, in answer to this ready message. The page there may post to
  // this window too, so only a port that echoes this document's own fresh
  // nonce counts. The shell there sees the message first and answers first.
  const nonce = fresh();
  listen(
    WINDOW,
    'message',
    (event) => {
      if (port || eventSource(event) !== PARENT) return;
      const data = eventData(event);
      const ports = eventPorts(event);
      if (data?.type !== 'albedo-artifact-port' || data.nonce !== nonce) return;
      if (ports.length !== 1) return;
      port = ports[0];
      portOnMessage(port, receive);
    },
    true,
  );
  PARENT.postMessage(
    { type: 'albedo-artifact-ready', token: TOKEN, nonce },
    '*',
  );
}

shell();
