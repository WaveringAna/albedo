// The same files serve two ways. `albedo web` marks the page it serves, and
// that page talks to the daemon behind it. Served from anywhere else, the page
// reaches a daemon by pairing.
const gateway =
  typeof document !== 'undefined'
    ? document.querySelector('meta[name="albedo-gateway"]')
    : null;

/** True on a page that `albedo web` did not serve, before and after it pairs. */
export const paired = typeof document !== 'undefined' && !gateway;

/**
 * The address for a link that leaves the app. On a loopback page the gateway
 * names an origin other devices can open; elsewhere the path stays relative.
 */
export function gatewayHref(path: string): string {
  const origin = gateway?.getAttribute('data-link-origin');
  return origin ? origin.replace(/\/$/, '') + path : path;
}
