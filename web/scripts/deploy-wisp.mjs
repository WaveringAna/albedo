import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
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
  if (!response.ok) {
    const detail = await response.json().catch(() => null);
    throw Object.assign(new Error(`${method}: HTTP ${response.status}`), {
      code: detail?.error,
    });
  }
  return response.json();
}

const publication = 'sh.albedo.deploy';
const revision = /^[0-9a-f]{40}$/;

// Use the PDS directly. A cached copy at the public hostname can lag a write.
async function currentRelease() {
  const query = new URLSearchParams({
    repo: did,
    collection: publication,
    rkey: site,
  });
  const response = await fetch(
    `${pds}/xrpc/com.atproto.repo.getRecord?${query}`,
    {
      cache: 'no-store',
      redirect: 'error',
      signal: AbortSignal.timeout(30_000),
    },
  );
  const result = await response.json();
  if (!response.ok) {
    if (response.status === 400 && result.error === 'RecordNotFound')
      return null;
    throw new Error(`getRecord: HTTP ${response.status}`);
  }
  const { cid, value } = result;
  if (
    typeof cid !== 'string' ||
    !cid ||
    value?.$type !== publication ||
    typeof value.commit !== 'string' ||
    !revision.test(value.commit) ||
    !['publishing', 'verified', 'failed'].includes(value.state)
  )
    throw new Error('Invalid web publication record');
  return { cid, commit: value.commit, state: value.state };
}

async function swapRelease(token, swapRecord, record) {
  const result = await post(
    'com.atproto.repo.putRecord',
    {
      repo: did,
      collection: publication,
      rkey: site,
      swapRecord,
      record: { $type: publication, ...record },
    },
    token,
  );
  if (!result.cid) throw new Error('Missing web publication CID');
  return result.cid;
}

function git(...args) {
  return execFileSync('git', args, {
    encoding: 'utf8',
    timeout: 120_000,
    stdio: ['ignore', 'pipe', 'inherit'],
  }).trim();
}

export function onMain() {
  const commit = git('rev-parse', 'HEAD');
  const shallow = git('rev-parse', '--is-shallow-repository') === 'true';
  git(
    'fetch',
    '--quiet',
    '--no-tags',
    '--filter=blob:none',
    ...(shallow ? ['--unshallow'] : []),
    'origin',
    'refs/heads/main',
  );
  if (!ancestor(commit, 'FETCH_HEAD'))
    throw new Error('Checkout is not on main');
  return commit;
}

function ancestor(a, b) {
  try {
    git('merge-base', '--is-ancestor', a, b);
    return true;
  } catch (error) {
    if (error.status === 1) return false;
    throw error;
  }
}

// wispctl writes files and the settings follow separately. Hold the claim
// through verification so a concurrent job cannot mix two builds' policies.
export async function publish(commit, token, deploy, wait = delay) {
  const deadline = Date.now() + 15 * 60_000;
  for (;;) {
    const current = await currentRelease();
    if (current && current.commit !== commit) {
      if (ancestor(commit, current.commit)) {
        console.log(`Skipped ${commit}: newer publication ${current.commit}`);
        return;
      }
      if (!ancestor(current.commit, commit))
        throw new Error('Unrelated web deployment histories');
    }
    if (current?.state === 'publishing') {
      if (Date.now() >= deadline)
        throw new Error(`Web publication still held by ${current.commit}`);
      await wait(10_000);
      continue;
    }
    if (current?.state === 'verified' && current.commit === commit) {
      console.log(`Already published ${commit}`);
      return;
    }
    let claim;
    try {
      claim = await swapRelease(token, current?.cid ?? null, {
        commit,
        state: 'publishing',
        run: randomUUID(),
      });
    } catch (error) {
      if (error.code !== 'InvalidSwap' || Date.now() >= deadline) throw error;
      await wait(1000);
      continue;
    }
    try {
      await deploy();
    } catch (error) {
      // A killed npx may leave its uploader alive. Don't release its claim.
      if (error.signal || error.code === 'ETIMEDOUT') throw error;
      // An upload may already have landed. Allow repair, never a rollback.
      await swapRelease(token, claim, { commit, state: 'failed' });
      throw error;
    }
    await swapRelease(token, claim, { commit, state: 'verified' });
    return;
  }
}

async function login(password) {
  const session = await post('com.atproto.server.createSession', {
    identifier: handle,
    password,
  });
  if (session.did !== did || !session.accessJwt) {
    throw new Error(`Expected an app-password session for ${handle}`);
  }
  return session.accessJwt;
}

async function writeSettings(record, token) {
  await post(
    'com.atproto.repo.putRecord',
    {
      repo: did,
      collection,
      rkey: site,
      record,
    },
    token,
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
  const publishedRules = settings.headers.map(
    ({ path = '/*', name, value }) => ({
      path,
      headers: [[name, value]],
    }),
  );
  const verify = async () => {
    await verifySite(checks, publishedRules);
    console.log(`Verified web build and response policy at ${origin}`);
  };
  if (option === '--check-live') return verify();
  const password = process.env.WISPCTL_APP_PASSWORD;
  if (!password) throw new Error('WISPCTL_APP_PASSWORD is unset');
  const commit = onMain();
  const token = await login(password);
  await publish(commit, token, async () => {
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
    await writeSettings(settings, token);
    await verify();
  });
}

if (import.meta.main) await main(...process.argv.slice(2));
