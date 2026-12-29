// Writes the content policy for the built page. The same files are served by
// `albedo web`, which sends its own stricter policy as a header, and by a
// static host, where a paired page reaches a daemon through a relay.
import { createHash } from 'node:crypto';
import { readdir, readFile, writeFile } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';
import { FRAME_SANDBOX, FRAME_SHELL } from '../src/lib/artifact-frame.ts';

/**
 * Adds the policy to the page built in `directory` and writes its _headers.
 * The web build calls this with the directory it wrote, which a caller may
 * choose with `vite build --outDir`.
 */
export async function writeSitePolicy(directory) {
  const root = pathToFileURL(`${directory}/`);
  const html = await readFile(new URL('index.html', root), 'utf8');
  const assets = await readdir(new URL('assets/', root));
  const localScripts = [
    ...html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/g),
  ];
  const hashes = [];
  for (const [, attributes, content] of localScripts) {
    if (!attributes) {
      hashes.push(
        `'sha256-${createHash('sha256').update(content).digest('base64')}'`,
      );
      continue;
    }
    const source = /(?:^|\s)src="\/assets\/([^"/]+\.js)"/.exec(attributes)?.[1];
    if (!source || !assets.includes(source) || content.trim()) {
      throw new Error('Page scripts must be in the built asset directory');
    }
  }
  if (!hashes.length || localScripts.length <= hashes.length) {
    throw new Error('Expected the inline bootstrap and the entry module');
  }

  // The relay comes from the invitation, and each daemon chooses its own, so a
  // paired page may open secure connections to any host. Scripts stay limited
  // to this build's files.
  const sources = (frames, workers, fallback) =>
    [
      `default-src ${fallback}`,
      `script-src 'self' 'wasm-unsafe-eval' ${hashes.join(' ')}`,
      "style-src 'self' 'unsafe-inline'",
      "img-src 'self' data: blob:",
      // The composer previews an attached clip from a data: URL.
      "media-src 'self' data: blob:",
      "font-src 'self' data:",
      "connect-src 'self' https: wss: ws://127.0.0.1:4319/iroh",
      `worker-src ${workers}`,
      "manifest-src 'self'",
      `frame-src ${frames}`,
      "object-src 'none'",
      "base-uri 'none'",
      "form-action 'none'",
    ].join('; ');
  // The page's own policy has to allow what `albedo web` uses: artifact frames
  // and blob workers from its origin. It still applies on a static host that
  // ignores _headers.
  const pagePolicy = sources("'self'", "'self' blob:", "'self'");
  // A static host is never framed by another site. It frames only its own
  // artifact document, which the rule for that path below sandboxes.
  const policy = sources("'self'", "'self'", "'none'");
  // The same sandbox `albedo web` puts on its /frame/ route. It gives the
  // artifact's page an origin of its own, away from the app's key and data.
  const sandbox = `sandbox ${FRAME_SANDBOX}`;
  // Keep the content restrictions even when a static server ignores _headers.
  const charset = '<meta charset="utf-8" />';
  if (!html.includes(charset)) {
    throw new Error('Cannot place the policy before the page scripts');
  }
  await writeFile(
    new URL('index.html', root),
    html.replace(
      charset,
      `${charset}
    <meta http-equiv="Content-Security-Policy" content="${pagePolicy}" />
    <meta name="referrer" content="no-referrer" />`,
    ),
  );

  // The artifact document is served at a folder's address, which is final on
  // every host. A host matches a rule against the address it finally serves, and
  // Cloudflare Pages moves `/name.html` to `/name` and `/name/index.html` to
  // `/name/` first. The file's own address gets the rule too, for a host that
  // serves it as named.
  const frameRules = [FRAME_SHELL, `${FRAME_SHELL}index.html`]
    .map(
      (path) => `${path}
  ! Content-Security-Policy
  ! X-Frame-Options
  Content-Security-Policy: ${sandbox}; frame-ancestors 'self'
  Cache-Control: no-cache
`,
    )
    .join('');

  // Cloudflare Pages and Netlify static deployments read this format. Other
  // servers must install these response headers explicitly.
  await writeFile(
    new URL('_headers', root),
    `/*
  Content-Security-Policy: ${policy}; frame-ancestors 'none'
  Referrer-Policy: no-referrer
  X-Content-Type-Options: nosniff
  X-Frame-Options: DENY
  Cross-Origin-Opener-Policy: same-origin
${frameRules}/
  Cache-Control: no-cache
/index.html
  Cache-Control: no-cache
/assets/*
  Cache-Control: public, max-age=31536000, immutable
`,
  );
}
