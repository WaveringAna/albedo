//// Web search as a provider extension answers it, under that extension's own
//// sign-in. The `web-search` extension ranks the providers and falls
//// through them in the user's order.

import albedo_bytes/scalars
import albedo_model as types
import albedo_model_stream
import albedo_openai
import albedo_sdk/network_context
import albedo_sdk/settings
import albedo_sdk/storage
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/pair
import gleam/result
import gleam/set
import gleam/string

/// What a model that searches is asked to do with the query.
pub const instructions =
  "Search the web to answer the question. Answer directly first, then the evidence: exact versions, dates, figures, and names, from primary sources where they exist. Say when sources disagree or the answer is uncertain. Cite every claim inline with its link."

pub type Query {
  Query(
    text: String,
    /// The most sources the answer should carry.
    limit: Int,
    /// The asking session, for providers that keep an account per session.
    session: String,
    /// The store scoped to the provider extension that answers.
    /// `extension.searches` sets it before the provider's `search` runs.
    storage: storage.Storage,
  )
}

pub type Source {
  Source(title: String, url: String, snippet: String, published: Option(String))
}

/// Grounded prose, empty from a plain search engine, and the pages behind it.
pub type Answer {
  Answer(text: String, sources: List(Source))
}

pub type Provider {
  Provider(
    /// The key the user's order names it by.
    name: String,
    label: String,
    search: fn(Query) -> Result(Answer, String),
  )
}

/// `searchModel` in `extension`'s own section: the model that extension
/// searches with, for its `SettingsPlugin` and `configured_model`.
pub fn model_settings(
  extension: String,
  label: String,
) -> settings.Section(Option(String)) {
  let model =
    settings.optional_text(
      "searchModel",
      "web search model",
      "The model web_search asks through this provider. Unset picks one from the provider's model list.",
    )
  settings.section(
    extension,
    label,
    settings.WebSearch,
    [settings.field(model)],
    settings.value(model, decode.success),
    Ok,
  )
}

/// The model `searchModel` names in `section`, when it names one the
/// extension can use.
pub fn configured_model(
  section: settings.Section(Option(String)),
) -> Option(String) {
  settings.load_section(section)
  |> result.unwrap(None)
}

/// Why a provider's HTTP exchange failed, short enough to list beside the
/// other providers' reasons.
pub fn failure(error: types.Error) -> String {
  case error {
    types.Refused(_, Some(status), detail) ->
      "HTTP " <> int.to_string(status) <> ": " <> short(detail)
    types.Refused(_, None, detail) -> short(detail)
    types.InvalidRequest(message)
    | types.ConnectionError(message)
    | types.InvalidEvent(message)
    | types.Unsupported(message) -> message
    types.Timeout(phase, _) -> "timed out " <> types.phase_name(phase)
    types.Cancelled -> "cancelled"
    types.EventTooLarge -> "a streamed event was too large"
    types.UnexpectedEnd -> "the stream ended before the answer did"
    types.Looped -> "the model kept writing the same text"
  }
}

fn short(detail: String) -> String {
  detail |> string.trim |> scalars.take(300)
}

/// The state `hear` folds `exchange`'s streamed payloads into, from
/// `initial`, as the stream left it. `hear` answers True once the answer is
/// complete; a stream that simply ends is complete too.
pub fn listen(
  exchange: albedo_openai.Exchange,
  initial: state,
  hear: fn(state, String) -> Result(#(state, Bool), types.Error),
) -> Result(state, String) {
  // The reducer runs in this process, so its last state comes back as a
  // message rather than through the turn, which has no room for it.
  let heard = process.new_subject()
  let done = fn(state) {
    process.send(heard, state)
    Ok(types.Turn(None, [], [], None, types.Complete, None, [], None))
  }
  let reducer =
    albedo_model_stream.wrap(
      initial,
      fn(state, data) {
        use #(state, complete) <- result.try(hear(state, data))
        case complete {
          True ->
            done(state) |> result.map(fn(turn) { #(state, [], Some(turn)) })
          False -> Ok(#(state, [], None))
        }
      },
      done,
    )
  use _ <- result.try(
    albedo_openai.exchange(
      exchange,
      network_context.transport(),
      reducer,
      fn(_) { types.Continue },
    )
    |> result.map_error(failure),
  )
  process.receive(heard, 0)
  |> result.replace_error("the stream ended without an answer")
}

/// `sources` without a second source for any url, first one kept, cut to
/// `limit`.
pub fn distinct(sources: List(Source), limit: Int) -> List(Source) {
  sources
  |> list.fold(#([], set.new()), fn(kept, source) {
    let #(sources, seen) = kept
    case set.contains(seen, source.url) {
      True -> kept
      False -> #([source, ..sources], set.insert(seen, source.url))
    }
  })
  |> pair.first
  |> list.reverse
  |> list.take(limit)
}
