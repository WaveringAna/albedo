//// The body the Responses count endpoint (`POST /responses/input_tokens`)
//// takes: the fields of a Responses request that shape its input, without
//// the ones that only steer generation or transport.

import albedo_model.{type Error, type Request, Responses} as types
import albedo_openai/bridge
import albedo_openai/generated/protocol as api
import albedo_openai/request as encode
import gleam/json.{type Json}
import gleam/option.{None, Some}
import gleam/result

/// `responses_body` of a request whose history is portable Chat Completions,
/// as a provider that streams Chat Completions but counts on Responses holds
/// it: assistant turns become the Responses items they correspond to.
pub fn portable_responses_body(request: Request) -> Result(Json, Error) {
  use input <- result.try(bridge.responses_inputs(request.input))
  responses_body(types.Request(..request, input:))
}

pub fn responses_body(request: Request) -> Result(Json, Error) {
  use _ <- result.try(encode.validate(request))
  use input <- result.map(encode.inputs(Responses, request.input))
  let options = request.options
  api.encode_count_request(api.CountRequest(
    model: request.model,
    input:,
    instructions: request.instructions,
    tools: case request.tools {
      [] -> None
      tools -> Some(encode.encode_tools(Responses, tools))
    },
    tool_choice: option.map(options.tool_choice, encode.tool_choice(
      Responses,
      _,
    )),
    reasoning: option.map(options.effort, fn(effort) {
      api.Reasoning(types.effort_name(effort))
    }),
    text: option.map(options.format, fn(format) {
      api.TextConfig(encode.response_format(Responses, format))
    }),
  ))
}
