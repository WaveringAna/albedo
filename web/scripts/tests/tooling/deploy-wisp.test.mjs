import assert from 'node:assert/strict';
import { test } from 'node:test';
import { wispSettings } from '../../deploy-wisp.mjs';
import { parseHeaders } from '../../static-headers.mjs';

const main = "script-src 'self' 'sha256-fixture'; frame-ancestors 'none'";
const frame = "sandbox allow-scripts; frame-ancestors 'self'";
const policy = `/*
  Content-Security-Policy: ${main}
  X-Frame-Options: DENY
  Referrer-Policy: no-referrer
/artifact-frame/
  ! Content-Security-Policy
  ! X-Frame-Options
  Content-Security-Policy: ${frame}
/artifact-frame/index.html
  ! Content-Security-Policy
  ! X-Frame-Options
  Content-Security-Policy: ${frame}
/assets/*
  Cache-Control: public, max-age=31536000, immutable
`;

test('wisp replaces the page policy on the frame without setting a frame-deny header there', () => {
  const { headers } = wispSettings(parseHeaders(policy));
  assert.deepEqual(
    headers.filter(({ name }) => name === 'X-Frame-Options'),
    ['/', '/index.html', '/index'].map((path) => ({
      path,
      name: 'X-Frame-Options',
      value: 'DENY',
    })),
  );
  assert.deepEqual(
    headers.filter(({ name }) => name === 'Content-Security-Policy'),
    [
      { name: 'Content-Security-Policy', value: main },
      {
        path: '/artifact-frame/',
        name: 'Content-Security-Policy',
        value: frame,
      },
      {
        path: '/artifact-frame/index.html',
        name: 'Content-Security-Policy',
        value: frame,
      },
    ],
  );
  assert.deepEqual(headers.at(-1), {
    path: '/assets/*',
    name: 'Cache-Control',
    value: 'public, max-age=31536000, immutable',
  });
});

test('wisp deployment refuses a build with no pairing or artifact frame protection', () => {
  assert.throws(
    () =>
      wispSettings(parseHeaders(policy.replace("frame-ancestors 'none'", ''))),
    /pairing page must forbid framing/,
  );
  assert.throws(
    () =>
      wispSettings(
        parseHeaders(policy.replaceAll(frame, "frame-ancestors 'self'")),
      ),
    /Missing artifact sandbox policy/,
  );
});

test('wisp deployment refuses header removals it cannot implement', () => {
  assert.throws(
    () => wispSettings(parseHeaders(policy + '  ! Referrer-Policy\n')),
    /Wisp cannot remove Referrer-Policy/,
  );
});
