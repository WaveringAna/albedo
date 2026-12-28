//// The `/web-search` page: the providers in the order a search tries them.

import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/provider_order as order
import albedo_sdk/provider_order/service
import albedo_sdk/settings
import albedo_sdk/web_search
import albedo_wire_router as router
import gleam/http/request
import gleam/http/response
import mist

/// The user's order, in the `web-search` section of extensions.json.
pub fn preferred() -> order.Order(web_search.Provider) {
  order.Order(
    "web-search",
    "web search",
    settings.WebSearch,
    fn(provider: web_search.Provider) { provider.name },
  )
}

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  case api.route("web-search", req.method, path) {
    Error(router.NotFound) ->
      Error(api.Failure(404, "not_found", "web search resource not found"))
    selected ->
      service.dispatch(
        listing(),
        daemon.invalidate,
        daemon.searches(),
        selected,
        req,
      )
  }
}

fn listing() -> service.Listing(web_search.Provider) {
  service.Listing(
    order: preferred(),
    collection: router.ListWebSearchProviders,
    label: fn(provider: web_search.Provider) { provider.label },
    summary: "the top provider searches; each one below is a fallback for when those above fail",
    empty_state: "no extension offers web search",
    kind: "web search",
    change: router.ChangeWebSearchProvider,
  )
}
