# Outbound proxies

The `network` settings section sends outbound connections directly or through a
named proxy, for everything or per service.
[`sdk/network`](../packages/albedo_sdk/src/albedo_sdk/network.gleam) declares
the section, parses its values, and resolves a service's route.
[`core_settings`](../apps/albedo/src/albedo/platform/settings/core_settings.gleam)
registers the section beside the daemon's other sections, so `/config` lists it
under Tools. Outbound routing is separate from the inbound
[OpenAI-compatible proxy](../extensions/proxy/README.md).

## Configure routes

The section has three optional fields in `extensions.json`:

- `proxies` names proxy URLs.
- `services` picks a route per service id. `default` sets the fallback route for
  every service without its own entry. When `default` is unset, those services
  connect directly.
- `profiles` sets a route per provider profile name for model requests,
  including generation, Fast and Daybreak checks, and Codex image generation.
  That route overrides the extension's service route. Quota polls, sign-in,
  catalogs, and discovery share accounts across profiles and keep the service
  route.

A route is `direct` or a name from `proxies`. `/config` shows `services` and
`profiles` as one picker per service or saved profile. A proxy URL has a scheme,
host, and port:

- `socks5://host:port` resolves the destination locally.
- `socks5h://host:port` sends the destination hostname to the proxy.
- `http://host:port` uses HTTP CONNECT, including for HTTP destinations.

The parser refuses a user, password, path, query, or fragment. Proxy
authentication is not supported. Setting a route does not start a proxy. The
proxy must already be reachable from the connecting machine.

```json
{
  "network": {
    "proxies": {
      "tunnel": "socks5h://127.0.0.1:1080",
      "tor": "socks5h://127.0.0.1:9050"
    },
    "services": { "default": "tunnel", "models": "direct" },
    "profiles": { "work": "tor" }
  }
}
```

The service ids are `honcho`, `photon`, `discord`, `colab`, `mcp`, `models` (the
models.dev catalog), and each routed provider or search extension's id, such as
`claude`, `codex`, `openai`, or `exa`. The parser refuses an unknown id. Tool
jobs, SSH commands, and the browser opened for OAuth ignore outbound routes. The
`searxng` extension also connects directly.

A model request uses the first route set in this order:

1. The profile's route.
2. The extension's service route.
3. `default`.
4. Direct connection.

Because `direct` counts as a set entry, setting `direct` on a service bypasses a
default proxy. `network.route` applies this order to an already parsed section
without reading settings, while `resolve` and `resolve_model` load the section
first and call `network.route`. Test the policy through `network.route` and
`settings.parse` rather than starting a daemon per combination.

## Failures

An invalid saved value fails every routed call instead of falling back to a
direct connection. A proxy that refuses or cannot be reached fails the call the
same way. Destination TLS still verifies the certificate and hostname through
the tunnel. Routed calls refuse command-based quota feeds and AWS
`credential_process` when a proxy route applies, because neither can honor a
proxy.

## Ownership

A route is the [`albedo_http`](workspace-packages.md) package's
[`route.Route`](../packages/albedo_http/src/albedo_http/route.gleam) type, which
is either `Direct` or a `Proxy` holding a scheme, host, and port. `sdk/network`
owns only the selection policy. Callers pass a route into the HTTP client rather
than having the client look one up.

[`network_context`](../packages/albedo_sdk/src/albedo_sdk/network_context.gleam)
stores the active route for the calling process. `routed(service, run)` resolves
a service's route and runs `run` under it. A spawned worker inherits its
caller's route through `carried`, which is also the `carry` callback in
[`parallel`](../packages/albedo_process/src/albedo_process/parallel.gleam)'s
`map_carrying`.

`connection_options()` combines the active route with Albedo's trusted roots
into connection options. Core's
[trust policy](../apps/albedo/src/albedo/platform/network/trust.gleam) starts
with the OS store, drops blocked roots, and lends the remaining roots through
[host resources](runtime.md#host-resources), which `connection_options()` reads
each time a connection opens. `transport()` adds the provider budget cap to
those options for the stream pump
[`albedo_model_stream/http`](../packages/albedo_model_stream/src/albedo_model_stream/http.gleam),
which takes them as an argument and reads no route itself.

[`sdk/http`](../packages/albedo_sdk/src/albedo_sdk/http.gleam), MCP's HTTP
transport, and Codex image generation pass `connection_options()`. Build both
`connection_options()` and `transport()` in the process that sends, because a
route belongs to the calling process. `sdk/http` passes `connection_options()`
to
[`albedo_http/buffered`](../packages/albedo_http/src/albedo_http/buffered.gleam),
which sends a direct request through `httpc` and a proxied request through the
streaming client, verifying HTTPS against those roots either way. Do not set
process-wide proxy environment variables or the global `httpc` proxy to route
one service.

[`extension`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam) routes
model provider requests, streams, catalogs, and search by extension id.
[Quota](quota.md) and
[`oauth_flows`](../packages/albedo_sdk/src/albedo_sdk/oauth_flows.gleam) route
polls and sign-in exchanges the same way. The HTTP client's
[connection coordinator](../packages/albedo_http/src/albedo_http/connect.gleam)
negotiates the tunnel before destination TLS, and connection pool keys include
the route. The Discord helper and Colab's SSH bridge receive the route in
`ALBEDO_OUTBOUND_PROXY`, read by
[`albedo_proxy`](../python/runtime/services/albedo_proxy.py). The WebSocket
client uses its socket routing functions. Discord and Colab import
[`albedo_proxy_http`](../python/runtime/services/albedo_proxy_http.py) for
synchronous HTTP, so preloading the browser binding leaves the HTTP client
unloaded.

## Related pages

- [Honcho](../extensions/honcho/README.md)
- [Persisted settings](settings.md)
- [Provider requests](provider-requests.md)
- [Photon iMessage](../extensions/photon/README.md) requires a direct route. A
  proxy route pauses the connection.
- [Discord](../extensions/discord/README.md)
- [Colab](../extensions/colab/README.md)
- [MCP](../extensions/mcp/README.md)
