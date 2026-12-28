// Prints a Caddyfile that serves web/dist as the static site, with the
// response headers site-policy.mjs wrote to dist/_headers. The container image
// (web/Containerfile) runs it after the build, so the server always sends the
// policy that matches the built page.
import { readFile } from 'node:fs/promises';
import { parseHeaders } from './static-headers.mjs';

const text = await readFile(
  new URL('../dist/_headers', import.meta.url),
  'utf8',
);
const rules = parseHeaders(text).map(({ path, headers }) => ({
  path,
  headers: headers.map(([name, value]) => {
    if (value === null) return `-${name}`;
    if (/["`{}]/.test(value)) {
      throw new Error(`Cannot write this header for Caddy: ${name}: ${value}`);
    }
    return `${name} "${value}"`;
  }),
}));
if (!rules.some((rule) => rule.path === '/*' && rule.headers.length)) {
  throw new Error('dist/_headers has no site-wide headers');
}
// Caddy removes a header when the response is written, after every header is
// set. A rule that drops a header and then sets it again would lose it, and
// setting it replaces the site-wide value anyway.
for (const rule of rules) {
  rule.headers = rule.headers.filter(
    (line) =>
      !line.startsWith('-') ||
      !rule.headers.some((other) => other.startsWith(`${line.slice(1)} "`)),
  );
}
// The site-wide rule goes first, so a rule for one path can replace its headers.
rules.sort((a, b) => (b.path === '/*') - (a.path === '/*'));

const block = (rule, index) => {
  if (rule.path === '/*') {
    return `\t\theader {\n${rule.headers.map((line) => `\t\t\t${line}`).join('\n')}\n\t\t}`;
  }
  return [
    `\t\t@rule${index} path ${rule.path}`,
    ...rule.headers.map((line) => `\t\theader @rule${index} ${line}`),
  ].join('\n');
};

console.log(`{
	admin off
	auto_https off
}

# TLS ends in front of this server, at an ingress or load balancer.
:8080 {
	root * /srv
	# Build output that is configuration, not part of the site.
	@internal path /_headers
	respond @internal 404
	# A route keeps this order. Caddy would otherwise apply the site-wide
	# headers last.
	route {
${rules.map(block).join('\n')}
	}
	file_server
}`);
