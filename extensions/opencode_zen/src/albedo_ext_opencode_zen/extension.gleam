//// OpenCode Zen provider over Chat Completions.
////
//// Zen serves one gateway's models, free tier included. A paid model goes out
//// with the profile's own key. A free-lane model is answered only for a
//// request shaped like the one OpenCode's own client sends: the client's
//// identity headers, a session id in the shape it mints, `stream: true`, and a
//// tool list that carries the names its agent sends (see
//// `shape_for_free_lane`). Everything else about the request, albedo's own
//// system prompt and tools included, is albedo's.

import albedo_ext_opencode_zen/accounts
import albedo_ext_opencode_zen/catalog
import albedo_ext_opencode_zen/client
import albedo_ext_opencode_zen/wire
import albedo_model as types
import albedo_openai
import albedo_sdk/extension
import albedo_sdk/rotation
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const provider_name = "opencode-zen"

pub fn extension() -> extension.Extension {
  extension.Extension(
    provider_name,
    "OpenCode Zen gateway via its API key, with live model discovery, the free tier's `-free` models included",
    ["models"],
    [
      extension.ModelsPlugin(catalog.catalog()),
      extension.ModelProviderPlugin(extension.chat_provider(
        provider_name,
        resolve,
      )),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- rotation.require_provider(
    context,
    provider_name,
    "OpenCode Zen",
    types.ChatCompletions,
  )
  use #(base_url, api_key) <- result.try(accounts.access(
    context.home,
    context.profile,
    context.session,
    context.keys,
  ))
  case string.trim(base_url) {
    "" -> Error("OpenCode Zen base URL is invalid")
    _ -> {
      let client =
        wire.Client(
          albedo_openai.client(types.ChatCompletions, base_url, api_key),
          client.session(context.session),
          client.project(context.home),
          client.user_agent(),
        )
      Ok(upstream(client))
    }
  }
}

/// An upstream served by the shared OpenAI-compatible stream. `wire.stream`
/// chooses the lane for each request's model, so a request for another model
/// on this upstream still gets its own lane. `count` stays None: OpenCode Zen
/// publishes no token-count endpoint.
fn upstream(client: wire.Client) -> extension.Upstream {
  extension.Upstream(
    client.connection.base_url,
    client.connection.protocol,
    fn(request, on_event) {
      let endpoint = Some(client.connection.base_url)
      catalog.catalog().lookup(request.model, endpoint)
      |> extension.with_model_facts("opencode-zen", request.model, endpoint)
      |> extension.within_listed_efforts(request, _)
      |> wire.stream(client, _, on_event)
    },
    explain,
    fn() { None },
    fn(_) { [] },
    types.any_images,
    extension.NoCeiling,
    None,
    None,
    None,
    files: None,
    keeps_threads: False,
  )
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.Refused(types.CredentialRejected, ..) ->
      Some(
        "OpenCode Zen rejected the credential; save an API key for this profile or set OPENCODE_ZEN_API_KEY",
      )
    types.Refused(types.AccountBlocked(types.NotEntitled), Some(403), _) ->
      Some(
        "OpenCode Zen refused this request: its free tier answers only a request shaped like OpenCode's own client — its identity headers, a `ses_` session id, streaming, and its tool names. Something in this request's shape was not accepted",
      )
    types.Refused(_, Some(403), detail) ->
      Some("OpenCode Zen refused this request: " <> detail)
    types.Refused(types.RateLimited(_), _, detail) ->
      Some("OpenCode Zen rate limited this request: " <> detail)
    types.Refused(_, Some(status), detail) ->
      Some("OpenCode Zen error (" <> int.to_string(status) <> "): " <> detail)
    _ -> None
  }
}
