import { execFileSync } from 'node:child_process';
import { readFile, readdir } from 'node:fs/promises';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { headersFor, parseHeaders } from './static-headers.mjs';

const handle = 'okami.mom';
const did = 'did:plc:3rwz3xfw2crswgifqgc3g7zh';
const pds = 'https://sharkgirl.pet';
const site = 'albedo-app';
const origin = 'https://app.albedo.sh';
const collection = 'place.wisp.settings';
const frame = '/artifact-frame/';
const csp = 'content-security-policy';
const frameOptions = 'x-frame-options';

export function wispSettings(rules) {
  const headers = [];
  for (const { path, headers: entries } of rules) {
    for (const [name, value] of entries) {
      const key = name.toLowerCase();
      if (value === null) {
        // Wisp can replace a header, but it cannot remove one.
        if (
          key === frameOptions ||
          entries.some(
            ([other, replacement]) =>
              other.toLowerCase() === key && replacement !== null,
          )
        )
          continue;
        throw new Error(`Wisp cannot remove ${name} at ${path}`);
      }
      if (path === '/*' && key === frameOptions) {
        // The app document must not be framed. The artifact document must be.
        for (const page of ['/', '/index.html', '/index']) {
          headers.push({ path: page, name, value });
        }
      } else if (path === '/*') {
        headers.push({ name, value });
      } else {
        headers.push({ path, name, value });
      }
    }
  }
  const page = headersFor(rules, '/');
  if (
    !page.get(csp)?.includes("frame-ancestors 'none'") ||
    page.get(frameOptions) !== 'DENY'
  ) {
    throw new Error('The pairing page must forbid framing');
  }
  for (const path of [frame, frame + 'index.html']) {
    const policy = headersFor(rules, path);
    if (
      !policy.get(csp)?.startsWith('sandbox ') ||
      !policy.get(csp)?.includes("frame-ancestors 'self'") ||
      policy.has(frameOptions)
    ) {
      throw new Error(`Missing artifact sandbox policy at ${path}`);
    }
  }
  return {
    $type: collection,
    directoryListing: false,
    cleanUrls: true,
    headers,
  };
}

async function post(method, value, token) {
  const response = await fetch(`${pds}/xrpc/${method}`, {
    method: 'POST',
    headers: {
      'content-type': 'application/json',
      ...(token ? { authorization: `Bearer ${token}` } : {}),
    },
    body: JSON.stringify(value),
    redirect: 'error',
    signal: AbortSignal.timeout(30_000),
  });
  if (!response.ok) throw new Error(`${method}: HTTP ${response.status}`);
  return response.json();
}

async function writeSettings(record, password) {
  const session = await post('com.atproto.server.createSession', {
    identifier: handle,
    password,
  });
  if (session.did !== did || !session.accessJwt) {
    throw new Error(`Expected an app-password session for ${handle}`);
  }
  await post(
    'com.atproto.repo.putRecord',
    {
      repo: did,
      collection,
      rkey: site,
      record,
    },
    session.accessJwt,
  );
}

async function verifySite(checks, rules) {
  const verify = async ([path, expected, mime]) => {
    const response = await fetch(origin + path, {
      cache: 'no-cache',
      redirect: 'error',
      signal: AbortSignal.timeout(15_000),
    });
    const body = Buffer.from(await response.arrayBuffer());
    if (!response.ok) throw new Error(`${path}: HTTP ${response.status}`);
    if (!body.equals(expected))
      throw new Error(`${path}: stale or unexpected body`);
    if (response.headers.get('content-type')?.split(';')[0] !== mime) {
      throw new Error(`${path}: expected ${mime}`);
    }
    const configured = headersFor(rules, path);
    for (const [name, value] of configured) {
      if (response.headers.get(name) !== value) {
        throw new Error(`${path}: unexpected ${name}`);
      }
    }
    if (!configured.has(frameOptions) && response.headers.has(frameOptions)) {
      throw new Error(`${path}: unexpected ${frameOptions}`);
    }
  };
  const deadline = Date.now() + 120_000;
  for (;;) {
    try {
      await Promise.all(checks.map(verify));
      return;
    } catch (error) {
      if (Date.now() >= deadline) throw error;
      await delay(5_000);
    }
  }
}

async function main(dist, option, ...extra) {
  if (!dist || (option && option !== '--check-live') || extra.length) {
    throw new Error('Usage: deploy-wisp.mjs <dist> [--check-live]');
  }
  const rules = parseHeaders(await readFile(join(dist, '_headers'), 'utf8'));
  const settings = wispSettings(rules);
  const wasm = (await readdir(join(dist, 'assets'))).find((name) =>
    /^albedo_iroh_bg-.*\.wasm$/.test(name),
  );
  if (!wasm)
    throw new Error('Build is missing the browser pairing WebAssembly');
  const checks = await Promise.all(
    [
      ['/', 'index.html', 'text/html'],
      [frame, 'artifact-frame/index.html', 'text/html'],
      [frame + 'index.html', 'artifact-frame/index.html', 'text/html'],
      [`/assets/${wasm}`, `assets/${wasm}`, 'application/wasm'],
    ].map(async ([path, file, mime]) => [
      path,
      await readFile(join(dist, file)),
      mime,
    ]),
  );
  if (option !== '--check-live') {
    const password = process.env.WISPCTL_APP_PASSWORD;
    if (!password) throw new Error('WISPCTL_APP_PASSWORD is unset');
    execFileSync(
      'npx',
      [
        '--yes',
        'wispctl@2.2.1',
        'deploy',
        handle,
        '--path',
        dist,
        '--site',
        site,
        '--yes',
      ],
      { stdio: 'inherit', timeout: 600_000 },
    );
    await writeSettings(settings, password);
  }
  const publishedRules = settings.headers.map(
    ({ path = '/*', name, value }) => ({
      path,
      headers: [[name, value]],
    }),
  );
  await verifySite(checks, publishedRules);
  console.log(`Verified web build and response policy at ${origin}`);
}

if (import.meta.main) await main(...process.argv.slice(2));
