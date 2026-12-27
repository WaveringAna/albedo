//// Native Google AI Studio models through the Gemini Developer API.
//// API-key snapshots, account limits and rotation use the shared SDK; Gemini
//// request, stream, thinking and portable replay policy use the shared codec.

import albedo_ext_google_ai_studio/accounts
import albedo_ext_google_ai_studio/catalog
import albedo_ext_google_ai_studio/wire
import albedo_model as types
import albedo_openai
import albedo_sdk/extension
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/rotation
import gleam/bool
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const provider_name = "google-ai-studio"

pub fn extension() -> extension.Extension {
  extension.Extension(
    provider_name,
    "Google AI Studio through the native Gemini Developer API with an API key",
    ["models"],
    [
      extension.KeyEnvironmentPlugin(fn(_, endpoint) {
        accounts.environment_names(endpoint)
      }),
      extension.ModelsPlugin(extension.ModelCatalog(
        catalog.lookup,
        catalog.list_models,
        None,
      )),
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
  use <- bool.guard(context.provider != provider_name, None)
  Some({
    let pool =
      pool(context.home, context.profile, context.session, context.keys)
    use connection <- result.map(pool.current())
    let features =
      rotation.Features(
        ..rotation.defaults(),
        images: types.ImageLimits(
          ..types.any_images,
          vision: types.gemini_vision,
        ),
        count: Some(fn(request) {
          use connection <- result.try(
            pool.current() |> result.map_error(types.InvalidRequest),
          )
          wire.count(connection.client, request)
        }),
      )
    key_accounts.configured(pool, connection, explain, features)
  })
}

/// Inline, pinned and rotating accounts follow the shared binding contract.
/// Unbound profiles also select saved keys associated with their endpoint.
fn pool(
  home: String,
  profile: String,
  session: String,
  keys: KeyEnvironment,
) -> rotation.Pool(key_accounts.Connection) {
  let session = case string.trim(session) {
    "" -> "albedo"
    id -> id
  }
  key_accounts.pool(
    fn() { accounts.select(home, profile, session, keys) },
    fn(account) {
      use endpoint <- result.map(accounts.endpoint(home, profile, account))
      let client =
        albedo_openai.client(
          types.ChatCompletions,
          endpoint,
          key_accounts.key(account),
        )
      albedo_openai.Client(..client, timeout_ms: 120_000)
    },
    wire.stream,
  )
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.InvalidRequest(message) -> Some(message)
    types.Refused(types.CredentialRejected, ..) ->
      Some("Google AI Studio rejected this API key; update it in /login")
    types.Refused(types.RateLimited(_), _, detail) ->
      Some("Google AI Studio rate limited this request: " <> detail)
    types.Refused(_, Some(status), detail) ->
      Some(
        "Google AI Studio error (" <> int.to_string(status) <> "): " <> detail,
      )
    _ -> None
  }
}
