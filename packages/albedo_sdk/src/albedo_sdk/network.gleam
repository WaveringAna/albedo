//// Outbound routes from the `network` settings section: `services` picks
//// `direct` or a name from `proxies` per service, `default` for the rest,
//// and `profiles` overrides a provider profile's model requests. A route is
//// the streaming transport's `route.Route`; this module owns only the policy
//// that picks one.

import albedo_http/route.{
  type Route, Direct, HttpConnect, Proxy, Socks5, Socks5h,
}
import albedo_sdk/profiles
import albedo_sdk/settings
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/uri

/// What a route is chosen for: albedo's own outbound services, or a provider
/// or search extension by its id.
pub type Service {
  Discord
  Colab
  Mcp
  Models
  Extension(id: String)
}

/// The extensions `services` offers a row for. `antigravity` is an extension
/// Albedo no longer has: a row saved for it must still load, and routes
/// nothing.
const extension_ids = [
  "albedo-proxy", "anthropic-api", "antigravity", "bedrock", "claude", "codex",
  "exa", "export", "github-copilot", "google-ai-studio", "honcho", "mistral",
  "openai", "opencode-go", "opencode-zen", "perplexity", "photon", "stencil",
  "vertex",
]

/// The keys `services` accepts besides `default`.
fn service_ids() -> List(String) {
  [
    service_key(Discord),
    service_key(Colab),
    service_key(Mcp),
    service_key(Models),
    ..extension_ids
  ]
}

fn service_key(service: Service) -> String {
  case service {
    Discord -> "discord"
    Colab -> "colab"
    Mcp -> "mcp"
    Models -> "models"
    Extension(id) -> id
  }
}

/// `socks5://host:port` (local DNS), `socks5h://host:port` (the proxy
/// resolves names) or `http://host:port` (CONNECT).
pub fn parse(url: String) -> Result(Route, String) {
  use parsed <- result.try(
    uri.parse(url) |> result.replace_error("invalid proxy URL"),
  )
  use scheme <- result.try(case parsed.scheme {
    Some("socks5") -> Ok(Socks5)
    Some("socks5h") -> Ok(Socks5h)
    Some("http") -> Ok(HttpConnect)
    _ -> Error("proxy scheme must be socks5, socks5h, or http")
  })
  case parsed {
    uri.Uri(userinfo: Some(_), ..) ->
      Error("proxy URL must not contain a user or password")
    uri.Uri(
      host: Some(host),
      port: Some(port),
      path: "",
      query: None,
      fragment: None,
      ..,
    )
      if host != "" && port > 0 && port <= 65_535
    -> Ok(Proxy(scheme, host, port))
    uri.Uri(path: "", query: None, fragment: None, ..) ->
      Error("proxy URL requires a host and a port")
    _ -> Error("proxy URL must not contain a path, query, or fragment")
  }
}

/// The saved `network` section.
pub opaque type Network {
  Network(
    proxies: Dict(String, String),
    services: Dict(String, String),
    profiles: Dict(String, String),
  )
}

fn proxies() -> settings.Setting(Dict(String, String)) {
  settings.map(
    "proxies",
    "proxies",
    "Named proxies: socks5h://host:port (the proxy resolves names), socks5://host:port or http://host:port.",
  )
}

fn services() -> settings.Setting(Dict(String, String)) {
  settings.choices(
    "services",
    "services",
    "The route each service takes.",
    fn() {
      [
        settings.Row("default", "direct"),
        ..list.map(service_ids(), settings.Row(_, "default"))
      ]
    },
    ["direct"],
    proxies(),
  )
}

fn profiles() -> settings.Setting(Dict(String, String)) {
  settings.choices(
    "profiles",
    "profiles",
    "The route each provider profile's model requests take.",
    fn() {
      profiles.providers(settings.home())
      |> result.unwrap([])
      |> list.map(fn(profile) { settings.Row(profile.name, profile.extension) })
    },
    ["direct"],
    proxies(),
  )
}

/// The `network` section, refusing unknown services and invalid proxies.
pub fn section() -> settings.Section(Network) {
  settings.section(
    "network",
    "outbound network",
    settings.Tools,
    [
      settings.field(proxies()),
      settings.field(services()),
      settings.field(profiles()),
    ],
    {
      use proxies <- settings.value(proxies())
      use services <- settings.value(services())
      use profiles <- settings.value(profiles())
      decode.success(Network(proxies, services, profiles))
    },
    check,
  )
}

fn check(network: Network) -> Result(Network, String) {
  use _ <- result.try(
    dict.to_list(network.proxies)
    |> list.try_each(fn(entry) {
      parse(entry.1)
      |> result.map_error(fn(reason) {
        "network proxies " <> entry.0 <> ": " <> reason
      })
    }),
  )
  case
    list.find(dict.keys(network.services), fn(service) {
      !list.contains(["default", ..service_ids()], service)
    })
  {
    Ok(service) -> Error("network services: unknown service " <> service)
    Error(_) -> Ok(network)
  }
}

/// `services[service]`, else `services["default"]`, else direct. An invalid
/// saved value or unknown proxy name is an error, never a direct connection.
pub fn resolve(service: Service) -> Result(Route, String) {
  use network <- result.try(settings.load_section(section()))
  route(network, None, service)
}

/// A model request's route: `profiles[profile]`, else `resolve(service)`.
pub fn resolve_model(
  profile: String,
  service: Service,
) -> Result(Route, String) {
  use network <- result.try(settings.load_section(section()))
  route(network, Some(profile), service)
}

/// The route `network` gives `service`, for a model request of `profile`
/// when there is one: `profiles[profile]`, else `services[service]`, else
/// `services["default"]`, else direct. It reads no settings.
pub fn route(
  network: Network,
  profile: Option(String),
  service: Service,
) -> Result(Route, String) {
  let by_profile = case profile {
    Some(profile) -> [dict.get(network.profiles, profile)]
    None -> []
  }
  first(
    network,
    list.append(by_profile, [dict.get(network.services, service_key(service))]),
  )
}

fn first(
  network: Network,
  routes: List(Result(String, Nil)),
) -> Result(Route, String) {
  let default = dict.get(network.services, "default")
  case list.find_map(list.append(routes, [default]), fn(found) { found }) {
    Error(_) | Ok("direct") -> Ok(Direct)
    Ok(name) ->
      dict.get(network.proxies, name)
      |> result.replace_error("no proxy named " <> name)
      |> result.try(parse)
  }
}

/// Null for direct, else `{"url": ...}`, as the Python helpers read it.
pub fn encode(route: Route) -> json.Json {
  case route {
    Direct -> json.null()
    Proxy(scheme, host, port) -> {
      let scheme = case scheme {
        Socks5 -> "socks5"
        Socks5h -> "socks5h"
        HttpConnect -> "http"
      }
      json.object([
        #("url", json.string(scheme <> "://" <> route.authority(host, port))),
      ])
    }
  }
}
