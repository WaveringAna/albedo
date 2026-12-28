// Serves a build of web/ the way a static host does, with the rules in its
// _headers file. Shared by the browser checks under test/manual.
import { existsSync, readFileSync, statSync } from 'node:fs';
import { createServer } from 'node:http';
import { extname, join, normalize } from 'node:path';
import { headersFor, parseHeaders } from '../../web/scripts/static-headers.mjs';

export const dist = join(import.meta.dirname, '../../web/dist');

const types = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript',
  '.mjs': 'text/javascript',
  '.css': 'text/css',
  '.wasm': 'application/wasm',
  '.json': 'application/json',
  '.png': 'image/png',
  '.svg': 'image/svg+xml',
  '.ico': 'image/x-icon',
  '.woff2': 'font/woff2',
  '.txt': 'text/plain',
};

const isFile = (file) => existsSync(file) && statSync(file).isFile();
const isFolder = (file) => existsSync(file) && statSync(file).isDirectory();

/**
 * Where a host sends a request for a path before it serves anything: a
 * folder's address gains its slash, as Caddy and Cloudflare Pages both do.
 * `pages` also takes the rest of Cloudflare Pages' rules: an address that
 * ends in `.html` or `/index.html` moves to the same address without it.
 */
function redirectFor(root, pathname, pages) {
  const file = join(root, pathname);
  if (!pathname.endsWith('/') && isFolder(file)) return pathname + '/';
  if (!pages) return null;
  if (pathname.endsWith('/index.html') && isFile(file))
    return pathname.slice(0, -'index.html'.length);
  if (pathname.endsWith('.html') && isFile(file))
    return pathname.slice(0, -'.html'.length);
  return null;
}

/** The file a host serves for a path, or null. */
function fileFor(root, pathname, pages) {
  const file = normalize(join(root, pathname));
  if (!file.startsWith(root) || pathname === '/_headers') return null;
  if (pathname.endsWith('/'))
    return isFile(join(file, 'index.html')) ? join(file, 'index.html') : null;
  if (isFile(file)) return file;
  // Cloudflare Pages serves `/name` from `name.html`.
  if (pages && isFile(file + '.html')) return file + '.html';
  return null;
}

/**
 * A server for the build in `root`. `extra` answers a request first when it
 * returns true. `pages` imitates Cloudflare Pages, which moves a request to
 * its final address first and then applies _headers to that address.
 * `headers: false` ignores _headers, as a plain file server does. `head` is
 * markup to add at the start of every page's head.
 */
export async function serveSite(
  extra = () => false,
  { root = dist, pages = false, headers = true, head = '' } = {},
) {
  root = normalize(root);
  const rules = headers
    ? parseHeaders(readFileSync(join(root, '_headers'), 'utf8'))
    : [];
  const server = createServer((req, res) => {
    const { pathname } = new URL(req.url, 'http://site.invalid');
    for (const [name, value] of headersFor(rules, pathname))
      res.setHeader(name, value);
    if (extra(req, res, pathname)) return;
    const moved = redirectFor(root, pathname, pages);
    if (moved) return res.writeHead(308, { location: moved }).end();
    const file = fileFor(root, pathname, pages);
    if (!file) return res.writeHead(404).end();
    let body = readFileSync(file);
    if (head && extname(file) === '.html')
      body = body.toString().replace('<head>', `<head>${head}`);
    res
      .writeHead(200, {
        'content-type': types[extname(file)] ?? 'application/octet-stream',
      })
      .end(body);
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  return { server, origin: `http://127.0.0.1:${server.address().port}` };
}

/**
 * Follows a host's redirects from `path` and returns the final address with
 * the headers of the response there.
 */
export async function settle(origin, path) {
  let at = path;
  for (let hops = 0; hops < 5; hops++) {
    const response = await fetch(origin + at, { redirect: 'manual' });
    await response.arrayBuffer();
    const location = response.headers.get('location');
    if (response.status < 300 || response.status >= 400 || !location)
      return { path: at, status: response.status, headers: response.headers };
    at = new URL(location, origin + at).pathname;
  }
  throw new Error(`${path} redirects too many times`);
}
