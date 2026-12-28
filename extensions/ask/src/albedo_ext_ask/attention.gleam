//// The profiles that score lines, in the order they are asked. The next one is
//// asked only when those above it fail: scores of two are never mixed.

import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/provider_order as order
import albedo_sdk/provider_order/service
import albedo_sdk/retrieval
import albedo_sdk/settings
import albedo_wire_router as router
import gleam/http/request
import gleam/http/response
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

/// The user's order, in the `ask` section of extensions.json.
fn preferred() -> order.Order(retrieval.Attender) {
  order.Order("ask", "Ask", settings.Tools, fn(attender: retrieval.Attender) {
    attender.profile
  })
}

/// One score per line, from the first profile that gives them. None when no
/// profile is on, and an error naming each failure when all of them fail.
pub fn score(
  attenders: List(retrieval.Attender),
  question: retrieval.Question,
) -> Result(Option(retrieval.Scores), String) {
  use preference <- result.try(order.load(preferred()))
  order.ranked(preferred(), attenders, preference)
  |> order.tried
  |> first(question, [])
}

fn first(
  attenders: List(retrieval.Attender),
  question: retrieval.Question,
  failed: List(String),
) -> Result(Option(retrieval.Scores), String) {
  case attenders, failed {
    [], [] -> Ok(None)
    [], _ -> Error(failed |> list.reverse |> string.join("; "))
    [attender, ..rest], _ ->
      case attender.attend(question) {
        Ok(scores) -> Ok(Some(scores))
        Error(reason) ->
          first(rest, question, [attender.profile <> ": " <> reason, ..failed])
      }
  }
}

pub fn dispatch(
  daemon: extension.Daemon,
  selected: Result(router.Route, router.Failure),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  let attenders =
    result.map(daemon.finders(), fn(finders) { finders.attenders })
  service.dispatch(listing(), daemon.invalidate, attenders, selected, req)
}

fn listing() -> service.Listing(retrieval.Attender) {
  service.Listing(
    order: preferred(),
    collection: router.ListAttentionProviders,
    label: fn(attender: retrieval.Attender) { attender.profile },
    summary: "the top profile picks the lines that answer a question; each one below is a fallback for when those above fail",
    empty_state: "no saved profile can score lines, so they are matched by words",
    kind: "attention",
    change: router.ChangeAttentionProvider,
  )
}
