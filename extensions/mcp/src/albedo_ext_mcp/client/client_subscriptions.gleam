//// The `subscriptions/listen` requests one MCP connection holds (2026-07-28
//// basic/patterns/subscriptions): which of them a notification was sent on,
//// what the server agreed to send on each, and what becomes of one that
//// ends, drops or goes unacknowledged. Besides the list-change subscription
//// it holds the resources a caller watches, each set on a subscription of
//// its own (server/resources, "Subscriptions"). `client` owns the
//// connection, so it opens them and carries out the `Step`s these return.

import albedo_env/log
import albedo_ext_mcp/client/client_protocol.{type Era, Modern, Reconnect}
import albedo_ext_mcp/protocol/http
import albedo_ext_mcp/protocol/jsonrpc.{type Incoming, type Rejection}
import albedo_ext_mcp/protocol/resources_wire
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string

/// The `_meta` key naming the `subscriptions/listen` request a notification
/// belongs to.
const subscription_key = "io.modelcontextprotocol/subscriptionId"

/// The notification a server sends first on each subscription, naming what
/// it agreed to send.
const acknowledgement = "notifications/subscriptions/acknowledged"

/// What becomes of the resources `watch` names.
pub type ResourceNotice {
  /// The server changed `uri`, a resource watched or one under it.
  Updated(uri: String)
  /// The server acknowledged the subscription and watches `uris`, those it
  /// agreed to of the ones asked for (2026-07-28
  /// basic/patterns/subscriptions, "Acknowledgment").
  Watching(uris: List(String))
  /// The subscription ended for `reason`. When `reopening`, it is asked for
  /// again after a backoff; otherwise the server closed, refused or
  /// cancelled it, or too many attempts in a row heard nothing, and it stays
  /// closed until `watch` asks again.
  Unwatched(reason: String, reopening: Bool)
}

/// What the client does next for its subscriptions.
pub type Step {
  /// Tell the server this client cancelled request `id`.
  Cancel(id: Int, reason: String)
  /// Close the list-change stream, if one is open, and ask for the list
  /// changes again: the `failures`th attempt in a row.
  Relist(failures: Int)
  /// Open a resource subscription asking for `uris`, the `failures`th
  /// attempt in a row, and hold it with `opened`.
  Watch(uris: List(String), failures: Int)
  /// Call `rewatch` after `wait_ms`.
  Rewatch(wait_ms: Int)
  /// Stop the worker holding a resource subscription's HTTP stream.
  Stop(worker: Pid)
}

/// The open `subscriptions/listen` requests, by id, the resources watched,
/// and how often and how long a dropped resource stream is opened again.
pub opaque type Subscriptions {
  Subscriptions(
    open: Dict(Int, Subscription),
    watch: Option(Watcher),
    max_failures: Int,
    max_wait_ms: Int,
  )
}

/// One open `subscriptions/listen` request. Its response, the server's
/// cancellation, or over HTTP the end of its stream ends it.
type Subscription {
  /// The list changes `on_change` and `on_events_change` hear of, as the
  /// filter flags it asked for.
  Lists(asked: List(String), acknowledged: Bool)
  /// The resource URIs `watch` asked for; `stream` is the worker holding it
  /// over HTTP.
  Resources(asked: List(String), stream: Option(Pid), acknowledged: Bool)
}

/// What `watch` asked for: the URIs, who hears what becomes of them, and how
/// many reopenings in a row heard nothing.
type Watcher {
  Watcher(uris: List(String), notify: fn(ResourceNotice) -> Nil, failures: Int)
}

/// What a notification's `_meta` says of the subscription it was sent on.
type Correlation {
  /// It names none, as a server older than 2026-07-28 sends it.
  Untagged
  /// It names something that is not a request id.
  Malformed
  /// It names a request this client holds no subscription for: one it
  /// never opened, or one that ended.
  Unheld
  Held(id: Int, subscription: Subscription)
}

/// No subscriptions. A dropped resource stream is opened again until more
/// than `max_failures` attempts in a row heard nothing, waiting at most
/// `max_wait_ms` between them.
pub fn new(max_failures: Int, max_wait_ms: Int) -> Subscriptions {
  Subscriptions(dict.new(), None, max_failures, max_wait_ms)
}

/// Holds list-change subscription `id`, asking for the filter flags `asked`,
/// in place of the one before it.
pub fn listing(
  subscriptions: Subscriptions,
  id: Int,
  asked: List(String),
) -> Subscriptions {
  let open = lists_closed(subscriptions).open
  Subscriptions(
    ..subscriptions,
    open: dict.insert(open, id, Lists(asked, False)),
  )
}

/// Drops the list-change subscription, whose stream ended.
pub fn lists_closed(subscriptions: Subscriptions) -> Subscriptions {
  let open =
    dict.filter(subscriptions.open, fn(_, open) {
      case open {
        Lists(..) -> False
        Resources(..) -> True
      }
    })
  Subscriptions(..subscriptions, open:)
}

/// Whether `message` is a notification to drop as sent on no subscription
/// of this client's. Over stdio every subscription shares the channel, so
/// the id in `_meta` is what tells them apart (2026-07-28
/// basic/transports/stdio), and a 2026-07-28 server stamps it on every
/// notification a subscription delivers (basic/patterns/subscriptions,
/// "Receiving Notifications"). Such a notification is dropped when it names
/// no subscription, a malformed or unheld one, or one that did not ask for
/// its type ("Opening a Stream"). A server older than 2026-07-28 names none.
pub fn foreign(
  subscriptions: Subscriptions,
  era: Option(Era),
  message: Incoming,
) -> Bool {
  case message {
    jsonrpc.Notification(method, params) ->
      case correlation(subscriptions, params), era {
        Held(_, subscription), _ -> !requested(subscription, method)
        Malformed, _ | Unheld, _ -> True
        Untagged, Some(Modern(_)) -> delivered(method)
        Untagged, _ -> False
      }
    _ -> False
  }
}

/// What `params` says of the subscription its notification was sent on.
fn correlation(subscriptions: Subscriptions, params: Dynamic) -> Correlation {
  case
    decode.run(params, decode.at(["_meta", subscription_key], decode.dynamic))
  {
    Error(_) -> Untagged
    Ok(named) ->
      case decode.run(named, decode.int), decode.run(named, decode.string) {
        Ok(id), _ -> held(subscriptions, id)
        _, Ok(_) -> Unheld
        Error(_), Error(_) -> Malformed
      }
  }
}

fn held(subscriptions: Subscriptions, id: Int) -> Correlation {
  case dict.get(subscriptions.open, id) {
    Ok(subscription) -> Held(id, subscription)
    Error(Nil) -> Unheld
  }
}

/// Whether a subscription delivers notifications of `method`: its
/// acknowledgement and the types its filter asked for.
fn delivered(method: String) -> Bool {
  method == acknowledgement || result.is_ok(filter_flag(method))
}

/// Whether `subscription` asked for notifications of `method`.
fn requested(subscription: Subscription, method: String) -> Bool {
  case subscription, filter_flag(method) {
    _, _ if method == acknowledgement -> True
    Lists(asked, _), Ok(flag) -> list.contains(asked, flag)
    Resources(..), Ok(flag) -> flag == "resourceSubscriptions"
    _, Error(Nil) -> False
  }
}

/// The `subscriptions/listen` filter flag that asks for notifications of
/// `method`.
fn filter_flag(method: String) -> Result(String, Nil) {
  case method {
    "notifications/tools/list_changed" -> Ok("toolsListChanged")
    "notifications/resources/list_changed" -> Ok("resourcesListChanged")
    "notifications/prompts/list_changed" -> Ok("promptsListChanged")
    "notifications/events/list_changed" -> Ok("eventsListChanged")
    "notifications/resources/updated" -> Ok("resourceSubscriptions")
    _ -> Error(Nil)
  }
}

/// Reads what a server agreed to send on one of this client's subscriptions
/// (2026-07-28 basic/patterns/subscriptions, "Acknowledgment"). A list
/// change it left out is one it does not send; nothing waits on one, so the
/// gap is logged, not failed. A resource it left out is one the watcher
/// hears is not watched.
pub fn acknowledged(
  subscriptions: Subscriptions,
  params: Dynamic,
) -> #(Subscriptions, List(Step)) {
  let agreed = agreed(params)
  case correlation(subscriptions, params) {
    Held(id, Lists(asked, _)) -> {
      let honoured = fn(flag) {
        dict.get(agreed, flag)
        |> result.try(fn(value) {
          decode.run(value, decode.bool) |> result.replace_error(Nil)
        })
        == Ok(True)
      }
      case list.filter(asked, fn(flag) { !honoured(flag) }) {
        [] -> Nil
        missing ->
          log.debug(
            "MCP subscription "
            <> int.to_string(id)
            <> " left out "
            <> string.join(missing, ", "),
          )
      }
      #(held_open(subscriptions, id, Lists(asked, True)), [])
    }
    Held(id, Resources(..)) ->
      dict.get(agreed, "resourceSubscriptions")
      |> result.try(fn(value) {
        decode.run(value, decode.list(decode.string))
        |> result.replace_error(Nil)
      })
      |> result.unwrap([])
      |> watching(subscriptions, id, _)
    _ -> #(subscriptions, [])
  }
}

/// The notification types an acknowledgement says the server agreed to send.
fn agreed(params: Dynamic) -> Dict(String, Dynamic) {
  decode.run(
    params,
    decode.at(["notifications"], decode.dict(decode.string, decode.dynamic)),
  )
  |> result.unwrap(dict.new())
}

fn held_open(
  subscriptions: Subscriptions,
  id: Int,
  subscription: Subscription,
) -> Subscriptions {
  let open = dict.insert(subscriptions.open, id, subscription)
  Subscriptions(..subscriptions, open:)
}

fn dropped_open(subscriptions: Subscriptions, id: Int) -> Subscriptions {
  Subscriptions(..subscriptions, open: dict.delete(subscriptions.open, id))
}

/// The newest resource subscription was acknowledged: the subscriptions it
/// replaces are cancelled. When it still asks for the URIs watched, the
/// watcher hears which of them the server agreed to watch; otherwise the
/// URIs asked for since it opened are asked for next.
fn watching(
  subscriptions: Subscriptions,
  id: Int,
  agreed: List(String),
) -> #(Subscriptions, List(Step)) {
  case subscriptions.watch, newest_resources(subscriptions) {
    Some(watch), Some(#(newest, Resources(asked:, stream:, ..)))
      if newest == id
    -> {
      let agreed = set.from_list(agreed)
      tell_watching(watch, asked, list.filter(asked, set.contains(agreed, _)))
      let acknowledged = Resources(asked, stream, True)
      let subscriptions =
        Subscriptions(
          ..held_open(subscriptions, id, acknowledged),
          watch: Some(Watcher(..watch, failures: 0)),
        )
      let #(subscriptions, retired) = retire(subscriptions, Some(id))
      let #(subscriptions, next) = rewatch(subscriptions)
      #(subscriptions, list.append(retired, next))
    }
    _, _ -> #(subscriptions, [])
  }
}

/// Tells the watcher which URIs are watched, when `asked` is still what it
/// watches.
fn tell_watching(
  watch: Watcher,
  asked: List(String),
  agreed: List(String),
) -> Nil {
  use <- bool.guard(asked != watch.uris, Nil)
  watch.notify(Watching(agreed))
}

/// Tells the watcher of a resource update, when its URI is one albedo
/// keeps.
pub fn updated(subscriptions: Subscriptions, params: Dynamic) -> Nil {
  let uri = decode.run(params, decode.at(["uri"], decode.string))
  case subscriptions.watch, uri {
    Some(watch), Ok(uri) ->
      case resources_wire.valid(uri) {
        True -> watch.notify(Updated(uri))
        False -> Nil
      }
    _, _ -> Nil
  }
}

/// The answer to request `id`, when it is a `subscriptions/listen` this
/// client holds: a result is the server closing it on purpose (2026-07-28
/// basic/patterns/subscriptions, "Graceful Closure"), an error its refusal.
pub fn answered(
  subscriptions: Subscriptions,
  id: Int,
  outcome: Result(Dynamic, Rejection),
) -> #(Subscriptions, List(Step)) {
  case outcome {
    Ok(_) -> ended(subscriptions, id, "the server closed it")
    Error(_) -> ended(subscriptions, id, "the server refused it")
  }
}

/// A server's `notifications/cancelled`, which a stdio server sends only to
/// tear down a subscription it holds (2026-07-28 schema,
/// CancelledNotification).
pub fn cancelled(
  subscriptions: Subscriptions,
  params: Dynamic,
) -> #(Subscriptions, List(Step)) {
  case decode.run(params, decode.at(["requestId"], decode.int)) {
    Ok(id) -> ended(subscriptions, id, "the server cancelled it")
    Error(_) -> #(subscriptions, [])
  }
}

/// The server's word that subscription `id` ended. It is not opened again,
/// unlike a stream that drops. The newest resource subscription ending ends
/// the ones it was replacing too, and the watcher hears why.
fn ended(
  subscriptions: Subscriptions,
  id: Int,
  reason: String,
) -> #(Subscriptions, List(Step)) {
  let newest =
    option.map(newest_resources(subscriptions), fn(found) { found.0 })
  let rest = dropped_open(subscriptions, id)
  case dict.get(subscriptions.open, id), subscriptions.watch {
    Error(Nil), _ -> #(subscriptions, [])
    Ok(Lists(..)), _ -> {
      log.debug(
        "MCP subscription " <> int.to_string(id) <> " ended: " <> reason,
      )
      #(rest, [])
    }
    Ok(Resources(stream:, ..)), Some(watch) if newest == Some(id) -> {
      watch.notify(Unwatched(reason, False))
      let #(rest, retired) = retire(rest, None)
      #(rest, list.append(stopped(stream), retired))
    }
    Ok(Resources(stream:, ..)), _ -> #(rest, stopped(stream))
  }
}

/// Subscription `id`, the `failures`th attempt in a row, should have been
/// acknowledged by now: a server sends that first (2026-07-28
/// basic/patterns/subscriptions, "Acknowledgment"), and a request that never
/// completes would hold its stream for good ("Implementations SHOULD
/// establish timeouts for all sent requests", basic/patterns/cancellation).
/// One still unacknowledged is cancelled and asked for again.
pub fn overdue(
  subscriptions: Subscriptions,
  id: Int,
  failures: Int,
) -> #(Subscriptions, List(Step)) {
  case dict.get(subscriptions.open, id) {
    Ok(Lists(acknowledged: False, ..)) -> {
      warn_overdue(id)
      #(dropped_open(subscriptions, id), [
        Cancel(id, "not acknowledged"),
        Relist(failures + 1),
      ])
    }
    Ok(Resources(stream:, acknowledged: False, ..)) -> {
      warn_overdue(id)
      let rest = dropped_open(subscriptions, id)
      let #(rest, reopen) =
        unwatched(rest, "it was not acknowledged", failures + 1, None)
      #(rest, list.flatten([closing(id, stream, "not acknowledged"), reopen]))
    }
    _ -> #(subscriptions, [])
  }
}

fn warn_overdue(id: Int) -> Nil {
  log.warning(
    "MCP subscription " <> int.to_string(id) <> " was not acknowledged in time",
  )
}

/// Watches `uris` and tells `notify` each update and what becomes of the
/// subscription; asking again replaces both. Only a 2026-07-28 server has
/// subscriptions to watch them on: for an older one the caller sends
/// `resources/subscribe` itself, and the updates it sends reach `notify` all
/// the same.
pub fn watch(
  subscriptions: Subscriptions,
  uris: List(String),
  notify: fn(ResourceNotice) -> Nil,
  era: Option(Era),
) -> #(Subscriptions, List(Step)) {
  let subscriptions =
    Subscriptions(..subscriptions, watch: Some(Watcher(uris, notify, 0)))
  case era {
    Some(Modern(_)) -> rewatch(subscriptions)
    _ -> #(subscriptions, [])
  }
}

/// Asks for a resource subscription to the URIs watched, unless the newest
/// one open asks for them already. Only one waits for its acknowledgement
/// at a time: the URIs asked for meanwhile are asked for once it is
/// acknowledged or overdue. Watching none cancels them all.
pub fn rewatch(subscriptions: Subscriptions) -> #(Subscriptions, List(Step)) {
  case subscriptions.watch, newest_resources(subscriptions) {
    None, _ -> #(subscriptions, [])
    Some(Watcher(uris: [], ..)), _ -> retire(subscriptions, None)
    Some(_), Some(#(_, Resources(acknowledged: False, ..))) -> #(
      subscriptions,
      [],
    )
    Some(Watcher(uris:, ..)), Some(#(_, Resources(asked:, ..)))
      if asked == uris
    -> #(subscriptions, [])
    Some(Watcher(uris:, failures:, ..)), _ -> #(subscriptions, [
      Watch(uris, failures),
    ])
  }
}

/// Holds resource subscription `id`, the one a `Watch` step opened for
/// `uris`; `stream` is the worker holding it over HTTP.
pub fn opened(
  subscriptions: Subscriptions,
  id: Int,
  uris: List(String),
  stream: Option(Pid),
) -> Subscriptions {
  held_open(subscriptions, id, Resources(uris, stream, False))
}

/// The newest resource subscription open, by id. The older ones are being
/// replaced by it.
fn newest_resources(
  subscriptions: Subscriptions,
) -> Option(#(Int, Subscription)) {
  dict.fold(subscriptions.open, None, fn(newest, id, open) {
    case open, newest {
      Resources(..), Some(#(found, _)) if found > id -> newest
      Resources(..), _ -> Some(#(id, open))
      Lists(..), _ -> newest
    }
  })
}

/// Cancels every resource subscription but `kept`: over stdio with a
/// `notifications/cancelled` naming its request, over HTTP by closing its
/// stream (2026-07-28 basic/patterns/cancellation, "Transport-Specific
/// Cancellation").
fn retire(
  subscriptions: Subscriptions,
  kept: Option(Int),
) -> #(Subscriptions, List(Step)) {
  let retired =
    dict.filter(subscriptions.open, fn(id, open) {
      case open {
        Resources(..) -> Some(id) != kept
        Lists(..) -> False
      }
    })
  let open = dict.drop(subscriptions.open, dict.keys(retired))
  let steps =
    dict.to_list(retired)
    |> list.flat_map(fn(entry) {
      let #(id, open) = entry
      case open {
        Resources(stream:, ..) -> closing(id, stream, "replaced")
        Lists(..) -> []
      }
    })
  #(Subscriptions(..subscriptions, open:), steps)
}

/// The steps that close resource subscription `id`: stopping the worker
/// holding its stream, or cancelling it when it has none.
fn closing(id: Int, stream: Option(Pid), reason: String) -> List(Step) {
  case stream {
    Some(worker) -> [Stop(worker)]
    None -> [Cancel(id, reason)]
  }
}

fn stopped(stream: Option(Pid)) -> List(Step) {
  option.values([option.map(stream, Stop)])
}

/// The workers holding resource subscriptions' HTTP streams, which end with
/// the client.
pub fn streams(subscriptions: Subscriptions) -> List(Pid) {
  dict.values(subscriptions.open)
  |> list.filter_map(fn(open) {
    case open {
      Resources(stream: Some(worker), ..) -> Ok(worker)
      _ -> Error(Nil)
    }
  })
}

/// The end of resource subscription `id`'s HTTP stream. A response that
/// closed it was read first and has ended it already; a stream that drops
/// is opened again after a backoff, as the list stream is.
pub fn streamed(
  subscriptions: Subscriptions,
  id: Int,
  end: http.StreamEnd,
) -> #(Subscriptions, List(Step)) {
  case dict.has_key(subscriptions.open, id), end {
    False, _ -> #(subscriptions, [])
    True, http.Dropped(_, retry, heard) ->
      dropped(subscriptions, id, retry, heard)
    True, http.Closed -> ended(subscriptions, id, "the server closed it")
    True, http.Unsupported | True, http.StreamSessionGone ->
      ended(subscriptions, id, "the server refused it")
    True, http.StreamChallenged(_, _) ->
      ended(subscriptions, id, "the server refused it")
  }
}

/// Forgets resource subscription `id`, whose stream dropped, and when it was
/// the newest, tells the watcher and asks for it again after the backoff.
fn dropped(
  subscriptions: Subscriptions,
  id: Int,
  retry: Option(Int),
  heard: Bool,
) -> #(Subscriptions, List(Step)) {
  let newest =
    option.map(newest_resources(subscriptions), fn(found) { found.0 })
  let rest = dropped_open(subscriptions, id)
  case subscriptions.watch {
    Some(watch) if newest == Some(id) -> {
      let failures = case heard {
        True -> 0
        False -> watch.failures + 1
      }
      unwatched(rest, "the server's stream dropped", failures, retry)
    }
    _ -> #(rest, [])
  }
}

/// Tells the watcher its resources are not watched for `reason`, unless a
/// failed replacement left an acknowledged request watching them all.
fn unwatched(
  subscriptions: Subscriptions,
  reason: String,
  failures: Int,
  retry: Option(Int),
) -> #(Subscriptions, List(Step)) {
  case subscriptions.watch {
    None -> #(subscriptions, [])
    Some(watch) -> {
      let watch = Watcher(..watch, failures:)
      let subscriptions = Subscriptions(..subscriptions, watch: Some(watch))
      case newest_resources(subscriptions) {
        // A failed replacement may have reverted to an acknowledged request
        // that already watches exactly the current set.
        Some(#(_, Resources(asked, _, True))) if asked == watch.uris -> {
          watch.notify(Watching(asked))
          #(subscriptions, [])
        }
        _ -> rewatched(subscriptions, watch, reason, retry)
      }
    }
  }
}

/// Asks for the watched resources again after the backoff, unless more than
/// `max_failures` attempts in a row went unheard: then their streams retire.
fn rewatched(
  subscriptions: Subscriptions,
  watch: Watcher,
  reason: String,
  retry: Option(Int),
) -> #(Subscriptions, List(Step)) {
  let decision =
    client_protocol.reopen(
      "",
      watch.failures,
      retry,
      subscriptions.max_failures,
      subscriptions.max_wait_ms,
    )
  case decision {
    Reconnect(wait_ms:, ..) -> {
      watch.notify(Unwatched(reason, True))
      #(subscriptions, [Rewatch(wait_ms)])
    }
    _ -> {
      watch.notify(Unwatched(reason, False))
      retire(subscriptions, None)
    }
  }
}
