/** Parse the path rules in a build's _headers file. */
export function parseHeaders(text) {
  const rules = [];
  for (const line of text.split('\n')) {
    if (!line.trim() || line.trim().startsWith('#')) continue;
    if (line.startsWith('/')) {
      rules.push({ path: line.trim(), headers: [] });
      continue;
    }
    const [, dropped] = /^\s+! (\S+)$/.exec(line) ?? [];
    const [, name, value] = /^\s+([^:!]+): (.*)$/.exec(line) ?? [];
    if (!rules.length || (!dropped && !name)) {
      throw new Error(`Invalid _headers rule: ${line}`);
    }
    rules.at(-1).headers.push(dropped ? [dropped, null] : [name, value]);
  }
  return rules;
}

/** Resolve the response headers for a request path. */
export function headersFor(rules, pathname) {
  const merged = new Map();
  for (const { path, headers } of rules) {
    const matches = path.endsWith('*')
      ? pathname.startsWith(path.slice(0, -1))
      : pathname === path;
    if (!matches) continue;
    for (const [name, value] of headers)
      if (value === null) merged.delete(name.toLowerCase());
      else merged.set(name.toLowerCase(), value);
  }
  return merged;
}
