//// The skills a session loaded, served to clients and drawn as a sidebar.

import albedo_ext_skills/loads
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/page
import albedo_sdk/skills/catalog
import albedo_wire/skills as wire
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/http/request
import gleam/http/response
import gleam/list
import gleam/result
import gleam/uri
import mist

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  case api.route("skills", req.method, path) {
    Ok(router.ListSkillLoads as route) -> {
      use query <- result.try(api.route_query(req, route))
      use filter <- result.try(api.decode_query_fields(
        query,
        params.decode_list_skill_loads_query,
      ))
      use items <- result.try(
        loads.list(daemon.storage, filter.session_id)
        |> result.map_error(api.Failure(503, "storage_failed", _)),
      )
      Ok(api.reply(
        200,
        wire.encode_skill_load_list(
          wire.SkillLoadList(list.map(items, summary)),
        ),
      ))
    }
    Error(router.MethodNotAllowed(methods)) ->
      Ok(api.allow(methods, "skill loads are read-only"))
    _ -> Error(api.Failure(404, "not_found", "skills resource not found"))
  }
}

fn summary(item: loads.Loaded) -> wire.SkillLoadSummary {
  wire.SkillLoadSummary(
    name: item.load.name,
    scope: catalog.wire_scope(item.load.scope),
    source: item.load.source,
    count: item.count,
    first_loaded_at: item.first_at,
    last_loaded_at: item.last_at,
  )
}

/// The skills the session loaded, first loaded first, each with where it
/// was found.
pub fn sidebar(sidebar: extension.Sidebar) -> Result(page.Glance, String) {
  use items <- result.try(loads.list(sidebar.storage, sidebar.session))
  Ok(page.Glance(
    "skills",
    list.map(items, fn(item) {
      page.Row(
        item.load.name,
        item.load.name,
        catalog.scope_name(item.load.scope),
        page.Muted,
        item.load.source,
      )
    }),
  ))
}

pub fn resource_url(session: String, _workspace: String) -> String {
  router.path(router.ListSkillLoads)
  <> "?session_id="
  <> uri.percent_encode(session)
}
