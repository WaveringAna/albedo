//// Profiles that score lines through Stencil's spotlight endpoint, or anything
//// that answers the same way. They cannot chat.

import albedo_ext_stencil/wire
import albedo_http/buffered
import albedo_model as types
import albedo_sdk/extension
import albedo_sdk/http
import albedo_sdk/key_accounts
import albedo_sdk/profiles
import albedo_sdk/retrieval
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/result

const name = "stencil"

/// Where a profile without an endpoint of its own sends.
const default_endpoint = "https://cloud.stencil.so/v1"

pub fn extension() -> extension.Extension {
  extension.Extension(
    name,
    "Scores lines against a question with Stencil",
    [],
    [
      extension.ModelsPlugin(extension.ModelCatalog(
        lookup: fn(_, _) { None },
        list: fn(provider, _, _) {
          case provider == name {
            True -> extension.Local(["whiskers-1.0.0"])
            False -> extension.Unlisted
          }
        },
        reload: None,
      )),
      extension.ModelProviderPlugin(extension.ModelProvider(
        catalog_provider: name,
        resolve: None,
        fast_mode: None,
        tiers: None,
        embed: None,
        attend: Some(attend),
      )),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn attend(
  context: extension.ModelContext,
  question: retrieval.Question,
) -> Result(retrieval.Scores, String) {
  use saved <- result.try(profiles.settings(
    context.home,
    context.profile,
    decode.optional_field("baseUrl", "", decode.string, decode.success),
  ))
  use account <- result.try(key_accounts.select(
    key_accounts.Profile(context.home, name, context.profile, context.keys),
    context.session,
  ))
  // A key goes only to the endpoint it was saved for.
  let #(endpoint, headers) = case account {
    None -> #(saved, [])
    Some(account) -> #(
      case key_accounts.endpoint(account) {
        "" -> saved
        own -> own
      },
      [#("authorization", "Bearer " <> key_accounts.key(account))],
    )
  }
  let endpoint = extension.clean_endpoint(endpoint)
  use #(status, body) <- result.try(
    http.post_json(
      option.unwrap(endpoint, default_endpoint) <> "/spotlight",
      headers,
      wire.request(
        context.model,
        thinking(context),
        question.text,
        question.source,
        question.lines,
      ),
      buffered.Timeouts(60_000, 10_000),
    )
    |> result.replace_error("Stencil could not be reached"),
  )
  wire.scores(status, body, list.length(question.lines))
}

/// The profile's effort as one of the two levels spotlight has.
fn thinking(context: extension.ModelContext) -> String {
  option.unwrap(context.effort, types.High)
  |> types.nearest_effort([types.Low, types.High])
  |> option.unwrap(types.High)
  |> types.effort_name
}
