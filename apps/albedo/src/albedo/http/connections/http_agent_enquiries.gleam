//// `/agent-enquiries/{profile}`: asking the agent of a profile what it
//// offers before the profile is saved or used, for a setup form. The
//// enquiry itself runs in `acp_client/enquiry`; this reads the request,
//// resolves the agent as a turn would, and answers how far it got.

import albedo/agent/acp_client/enquiry
import albedo/agent/acp_client/sign_in
import albedo/http/http_api
import albedo/platform/refusal
import albedo/platform/settings/settings
import albedo/runtime
import albedo/session/registry.{type Config, type Message}
import albedo_bytes/scalars
import albedo_sdk/extension
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/profiles
import albedo_wire/common
import albedo_wire/models
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http.{Get, Put}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import mist

pub fn enquiry(
  config: Config,
  registry: Subject(Message),
  profile: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    case req.method {
      Put -> begin(config, registry, profile, req)
      Get -> {
        use _ <- result.try(sdk_http_api.empty_body(req))
        enquiry.progress(config.home, profile)
        |> result.map(answer(profile, _))
        |> result.replace_error(
          http_api.native_failure(#(
            404,
            "enquiry_not_found",
            "no enquiry was begun for profile " <> profile,
          )),
        )
      }
      _ -> {
        enquiry.cancel(config.home, profile)
        Ok(sdk_http_api.no_content())
      }
    }
  }
  http_api.answer(outcome)
}

fn begin(
  config: Config,
  registry: Subject(Message),
  name: String,
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  use submitted <- result.try(sdk_http_api.schema_body(
    req,
    models.agent_enquiry_request_decoder(),
  ))
  let change =
    option.then(submitted.agent, fn(agent) {
      common.encode_provider_agent_patch(agent)
      |> json.to_string
      |> json.parse(decode.dynamic)
      |> option.from_result
    })
  use host <- result.try(
    registry.host(registry) |> result.map_error(refusal.failure),
  )
  begun(config.home, host, name, submitted.extension, change)
  |> result.map(answer(name, _))
}

/// Begins or joins the enquiry of the profile `name` as it would be saved
/// with `change`, a providers patch's `agent`, and answers how far it is.
pub fn begun(
  home: String,
  host: runtime.Runtime,
  name: String,
  extension: Option(String),
  change: Option(decode.Dynamic),
) -> Result(enquiry.Progress, sdk_http_api.Failure) {
  use profile <- result.try(
    settings.profile_with_agent(home, name, extension, change)
    |> result.map_error(http_api.native_failure),
  )
  use launch <- result.try(
    extension.agent_launch(runtime.installed(host), profile.extension)
    |> option.to_result(
      http_api.native_failure(#(
        409,
        "not_an_agent_profile",
        "extension " <> profile.extension <> " runs no agent for its profiles",
      )),
    ),
  )
  // What a turn would refuse the profile for is how the enquiry failed: a
  // form shows either the same way.
  let flavor = flavor(profile)
  let begun = case launch(profile), profile.agent {
    Ok(launch), Some(agent) ->
      enquiry.begin(
        home,
        runtime.ledger(host),
        enquiry.Agent(profile.name, agent.command, launch),
        sign_in.advice(flavor),
        sign_in.waiting(flavor),
      )
    Error(why), _ -> Ok(enquiry.Failed(why))
    Ok(_), None -> Ok(enquiry.Failed("profile " <> name <> " names no agent"))
  }
  result.replace_error(
    begun,
    http_api.native_failure(#(
      429,
      "too_many_enquiries",
      "other agents are being asked. Try again once they have answered",
    )),
  )
}

fn flavor(profile: profiles.Provider) -> profiles.AgentFlavor {
  option.map(profile.agent, fn(agent) { agent.flavor })
  |> option.unwrap(profiles.GenericAgent)
}

fn answer(
  profile: String,
  progress: enquiry.Progress,
) -> response.Response(mist.ResponseData) {
  let #(state, offered, message): #(_, _, Option(String)) = case progress {
    enquiry.Asking -> #(models.AgentEnquiryStateAsking, [], None)
    enquiry.SigningIn(note) -> #(
      models.AgentEnquiryStateSigningIn,
      [],
      Some(note),
    )
    enquiry.Answered(offers) -> #(
      models.AgentEnquiryStateAnswered,
      offers.models,
      None,
    )
    enquiry.Failed(why) -> #(models.AgentEnquiryStateFailed, [], Some(why))
    enquiry.Cancelled -> #(models.AgentEnquiryStateCancelled, [], None)
  }
  sdk_http_api.reply(
    200,
    models.encode_agent_enquiry(models.AgentEnquiry(
      profile:,
      state:,
      models: list.take(offered, 256)
        |> list.map(fn(model) {
          models.AgentEnquiryModel(
            id: scalars.take(model.value, 512),
            name: scalars.take(model.name, 512),
          )
        }),
      message: option.map(message, scalars.take(_, 4096)),
    )),
  )
}
