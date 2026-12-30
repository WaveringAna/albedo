//// Session listing and the bounded invalidation follow the `/events` socket
//// opens.

import albedo/http/configuration/http_wire
import albedo/http/connections/http_acp
import albedo/http/http_api
import albedo/platform/bus/bus
import albedo/platform/refusal
import albedo/runtime
import albedo/session
import albedo/session/registry.{type Config, type Message}
import albedo/session/registry/session_collection
import albedo_clock
import albedo_process/parallel
import albedo_sdk/http_api as sdk_http_api
import albedo_wire/common
import albedo_wire/sessions as wire
import albedo_wire/unreferenced as stream
import albedo_wire_params as params
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

/// How long a page waits for its loaded sessions. An actor answers at once
/// unless something holds it, such as a rewind of a long history.
const live_timeout_ms = 1500

fn collection_filter(
  config: Config,
  host: runtime.Runtime,
  query: params.ListSessionsQuery,
) -> Result(session_collection.Filter, sdk_http_api.Failure) {
  use _ <- result.try(
    validate_relations([
      query.parent_id,
      query.family_id,
      query.started_by,
    ]),
  )
  use #(include_reload, exclude_reload) <- result.try(reload_lists(
    config,
    host,
    query.needs_reload,
  ))
  Ok(session_collection.Filter(
    query.parent_id,
    query.family_id,
    query.started_by,
    query.workspace,
    query.search,
    query.archived,
    query.acp,
    query.worktree,
    query.pinned,
    query.children,
    query.empty,
    query.sort == "frequent",
    include_reload,
    exclude_reload,
  ))
}

fn validate_relations(
  relations: List(Option(String)),
) -> Result(Nil, sdk_http_api.Failure) {
  use <- bool.guard(
    when: list.length(option.values(relations)) > 1,
    return: Error(sdk_http_api.invalid(
      "choose one parent, family or started_by filter, and an activity/frequent sort",
    )),
  )
  Ok(Nil)
}

fn reload_lists(
  config: Config,
  host: runtime.Runtime,
  needs_reload: Option(Bool),
) -> Result(#(Option(List(String)), List(String)), sdk_http_api.Failure) {
  case needs_reload {
    None -> Ok(#(None, []))
    Some(required) -> {
      use pending <- result.try(
        runtime.needs_reload(host, config.home)
        |> result.map_error(refusal.unavailable),
      )
      case required {
        True -> Ok(#(Some(pending), []))
        False -> Ok(#(None, pending))
      }
    }
  }
}

fn collection_key() -> decode.Decoder(session_collection.Key) {
  use opens <- decode.field("opens", decode.int)
  use activity <- decode.field("activity", decode.int)
  use id <- decode.field("id", decode.string)
  decode.success(session_collection.key(id:, opens:, activity:))
}

pub fn read(
  config: Config,
  registry: Subject(Message),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use #(query, pairs) <- result.try(
      sdk_http_api.decode_query_request_with_pairs(
        req,
        params.decode_list_sessions_query,
      ),
    )
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use filter <- result.try(collection_filter(config, host, query))
    page_collection(config, registry, host, req, query, pairs, filter)
  }
  http_api.answer(outcome)
}

fn page_collection(
  config: Config,
  registry: Subject(Message),
  host: runtime.Runtime,
  req: request.Request(BitArray),
  query: params.ListSessionsQuery,
  pairs: List(#(String, String)),
  filter: session_collection.Filter,
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  let binding = http_api.page_binding(req, pairs)
  use cursor <- result.try(parse_collection_cursor(
    config.token,
    binding,
    query.next,
  ))
  use page <- result.try(
    session_collection.page(runtime.ledger(host), filter, cursor, query.limit)
    |> result.map_error(refusal.failure),
  )
  let ids = list.map(page.items, fn(item) { item.info.id })
  use workers <- result.try(
    registry.existing_many(registry, ids) |> result.map_error(refusal.failure),
  )
  let items = summaries(page.items, workers, live_timeout_ms)
  let next =
    option.map(page.next, fn(key) {
      sdk_http_api.page_token(
        config.token,
        binding,
        json.to_string(
          json.object([
            #("opens", json.int(key.opens)),
            #("activity", json.int(key.activity)),
            #("id", json.string(key.id)),
          ]),
        ),
      )
    })
  let family =
    option.map(page.family, fn(family) {
      wire.SessionPageFamily(
        root_id: family.root_id,
        revision: "family-"
          <> family.root_id
          <> "-"
          <> int.to_string(family.revision),
      )
    })
  Ok(sdk_http_api.reply(
    200,
    wire.encode_session_page(wire.SessionPage(items:, next:, family:)),
  ))
}

fn parse_collection_cursor(
  token_secret: String,
  binding: String,
  next: Option(String),
) -> Result(Option(session_collection.Key), sdk_http_api.Failure) {
  case next {
    None -> Ok(None)
    Some(token) -> {
      use state <- result.try(
        sdk_http_api.page_state(token_secret, binding, token)
        |> result.replace_error(sdk_http_api.invalid(
          "session continuation does not belong to this query",
        )),
      )
      json.parse(state, collection_key())
      |> result.map(Some)
      |> result.replace_error(sdk_http_api.invalid(
        "invalid session continuation",
      ))
    }
  }
}

/// The page's rows, with the live facts of the sessions in `workers`. The
/// actors are asked side by side, so together they delay the page by at most
/// `timeout_ms`, and one that does not answer costs only its own live facts.
@internal
pub fn summaries(
  items: List(session_collection.Item),
  workers: Dict(String, session.Session),
  timeout_ms: Int,
) -> List(wire.SessionSummary) {
  let now = albedo_clock.system_ms()
  let loaded = dict.to_list(workers)
  let reads =
    parallel.map(loaded, list.length(loaded), fn(entry) {
      session.summary(entry.1, within: timeout_ms)
    })
  let live =
    list.map2(loaded, reads, fn(entry, read) {
      #(entry.0, observed(entry.1, read))
    })
    |> dict.from_list
  use durable <- list.map(items)
  let id = durable.info.id
  let acp = case durable.acp {
    True -> Some(http_acp.listed_state(id))
    False -> None
  }
  dict.get(live, id)
  |> result.unwrap(http_wire.NotLoaded)
  |> http_wire.summary(durable, _, now, acp)
}

fn observed(
  worker: session.Session,
  read: Result(session.Summary, String),
) -> http_wire.Live {
  case read {
    Ok(summary) -> http_wire.Answered(summary)
    Error(_) ->
      // An unloading session can stop after the lookup.
      case session.alive(worker) {
        True -> http_wire.Unanswered
        False -> http_wire.NotLoaded
      }
  }
}

pub fn overflow_batch() -> String {
  events_batch([
    stream.encode_collection_overflow_event(stream.CollectionOverflowEvent(
      common.EmptyRequest,
    ))
    |> json.to_string,
  ])
}

// Bus payloads are already encoded. Joining them avoids rebuilding a JSON
// tree for every subscriber.
fn events_batch(encoded: List(String)) -> String {
  "{\"events\":[" <> string.join(encoded, ",") <> "]}"
}

/// A collection subscription owned by the process that opens it.
pub opaque type Follow {
  Follow(
    config: Config,
    host: runtime.Runtime,
    query: params.ListSessionsQuery,
    subscription: bus.Subscription,
  )
}

pub fn open(
  config: Config,
  host: runtime.Runtime,
  parameters: List(#(String, String)),
  notify: fn() -> Nil,
) -> Result(Follow, sdk_http_api.Failure) {
  use query <- result.try(sdk_http_api.decode_query_fields(
    parameters,
    params.decode_list_sessions_query,
  ))
  let subscription = bus.subscribe_filtered(process.self(), notify, [])
  let follow = Follow(config, host, query, subscription)
  case refresh(follow) {
    Ok(_) -> Ok(follow)
    Error(reason) -> {
      close(follow)
      Error(reason)
    }
  }
}

fn refresh(follow: Follow) -> Result(Nil, sdk_http_api.Failure) {
  let revision = bus.filter_revision(follow.subscription)
  use filter <- result.try(collection_filter(
    follow.config,
    follow.host,
    follow.query,
  ))
  use ids <- result.try(
    session_collection.ids(runtime.ledger(follow.host), filter)
    |> result.map_error(refusal.failure),
  )
  bus.set_filter(follow.subscription, revision, ids)
  Ok(Nil)
}

/// Return the initial batch or queued events; an empty drain returns None.
pub fn next(
  follow: Follow,
  initial: Bool,
) -> Result(Option(String), sdk_http_api.Failure) {
  let batch = case initial {
    True ->
      Ok(Some(
        stream.encode_collection_ready_batch(
          stream.CollectionReadyBatch(events: #(
            stream.CollectionReadyEvent(common.EmptyRequest),
            stream.CollectionResetEvent(stream.CollectionResetEventData),
          )),
        )
        |> json.to_string,
      ))
    False ->
      case bus.drain(follow.subscription) {
        bus.Overflow -> Error(refusal.unavailable("collection_overflow"))
        bus.Batch(encoded, invalidated) -> {
          use _ <- result.try(case invalidated {
            True -> refresh(follow)
            False -> Ok(Nil)
          })
          Ok(case encoded {
            [] -> None
            _ -> Some(events_batch(encoded))
          })
        }
      }
  }
  use batch <- result.try(batch)
  case
    string.code_unit_size(option.unwrap(batch, ""))
    <= sdk_http_api.response_limit - 1024
  {
    True -> Ok(batch)
    False -> Error(refusal.unavailable("collection_overflow"))
  }
}

pub fn ack(follow: Follow, wake_consumed: Bool) -> Nil {
  bus.rearm(follow.subscription, wake_consumed)
}

pub fn close(follow: Follow) -> Nil {
  bus.unsubscribe(follow.subscription)
}
