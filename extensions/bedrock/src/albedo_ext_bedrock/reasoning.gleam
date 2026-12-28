//// Verified Converse reasoning controls. Model IDs are exact AWS identifiers,
//// not name heuristics. See robot-docs/auth.md for the provider documentation.

import albedo_anthropic/request as messages
import albedo_ext_bedrock/generated/unreferenced as sub
import albedo_model as types
import gleam/bool
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

type SamplingPolicy {
  NoSampling
  Fable5Sampling
  Fable51Sampling
}

type Control {
  Adaptive(SamplingPolicy)
  Opus45
  Nova
  OpenAI
}

type Capability {
  Capability(control: Control, levels: List(types.Effort), scopes: List(String))
}

/// The exact levels this adapter can send; unknown models have no mapping.
/// A profile's catalog must not substitute another provider's effort levels.
pub fn efforts(model: String) -> List(types.Effort) {
  case capability(model) {
    Some(info) -> info.levels
    None -> []
  }
}

/// The reasoning fields for the level `efforts` lists nearest the one the
/// request asks for. Absence is deliberately not a default: a request without
/// an effort, or for a model without a verified mapping, leaves the original
/// wire unchanged.
pub fn additional_fields(
  request: types.Request,
) -> Result(Option(Json), types.Error) {
  let chosen = {
    use wanted <- option.then(request.options.effort)
    use info <- option.then(capability(request.model))
    use level <- option.map(types.nearest_effort(wanted, info.levels))
    #(info, level)
  }
  case chosen {
    None -> Ok(None)
    Some(#(info, level)) -> {
      use _ <- result.try(validate_controls(
        info.control,
        level,
        request.options,
      ))
      let name = types.effort_name(level)
      let effort = messages.output_effort(level)
      Ok(
        Some(case info.control {
          Adaptive(_) ->
            sub.encode_adaptive_reasoning_fields(sub.AdaptiveReasoningFields(
              thinking: messages.adaptive_thinking(None).1,
              output_config: effort.1,
            ))
          Opus45 ->
            sub.encode_opus45_reasoning_fields(sub.Opus45ReasoningFields(
              anthropic_beta: ["effort-2025-11-24"],
              output_config: effort.1,
            ))
          Nova ->
            sub.encode_nova_reasoning_fields(
              sub.NovaReasoningFields(reasoning_config: sub.NovaReasoningConfig(
                max_reasoning_effort: name,
              )),
            )
          OpenAI ->
            sub.encode_open_ai_reasoning_fields(sub.OpenAiReasoningFields(
              reasoning_effort: name,
            ))
        }),
      )
    }
  }
}

fn validate_controls(
  control: Control,
  level: types.Effort,
  options: types.Options,
) -> Result(Nil, types.Error) {
  let sampling = options.temperature != None || options.top_p != None
  case control {
    Adaptive(policy) -> {
      use _ <- result.try(validate_adaptive_sampling(policy, options))
      case options.tool_choice {
        Some(types.AnyTool) | Some(types.NamedTool(_)) ->
          Error(types.InvalidRequest(
            "Claude adaptive thinking cannot be combined with forced tool choice",
          ))
        _ -> Ok(Nil)
      }
    }
    Nova if level == types.High && sampling ->
      Error(types.InvalidRequest(
        "Nova high reasoning effort cannot be combined with temperature or top_p",
      ))
    _ -> Ok(Nil)
  }
}

fn validate_adaptive_sampling(
  policy: SamplingPolicy,
  options: types.Options,
) -> Result(Nil, types.Error) {
  case policy {
    NoSampling -> {
      use <- bool.guard(
        options.temperature != None || options.top_p != None,
        Error(types.InvalidRequest(
          "Claude adaptive thinking cannot be combined with temperature or top_p",
        )),
      )
      Ok(Nil)
    }
    Fable5Sampling | Fable51Sampling -> validate_fable_sampling(policy, options)
  }
}

fn validate_fable_sampling(
  policy: SamplingPolicy,
  options: types.Options,
) -> Result(Nil, types.Error) {
  use <- bool.guard(
    options.temperature != None && options.temperature != Some(1.0),
    Error(types.InvalidRequest(
      "Claude Fable/Mythos reasoning requires temperature 1.0 or unset",
    )),
  )
  use <- bool.guard(
    policy == Fable51Sampling
      && options.temperature != None
      && options.top_p != None,
    Error(types.InvalidRequest(
      "Claude Fable 5.1/Mythos 5.1 cannot combine temperature and top_p",
    )),
  )
  case policy, options.top_p {
    Fable5Sampling, Some(top_p) if top_p <. 0.99 || top_p >=. 1.0 ->
      Error(types.InvalidRequest(
        "Claude Fable 5 reasoning requires top_p >= 0.99 and < 1.0 or unset",
      ))
    Fable51Sampling, Some(top_p) if top_p != 0.99 ->
      Error(types.InvalidRequest(
        "Claude Fable 5.1/Mythos 5.1 reasoning requires top_p 0.99 or unset",
      ))
    _, _ -> Ok(Nil)
  }
}

fn capability(model: String) -> Option(Capability) {
  use id <- option.then(model_identity(model))
  let #(scope, base) = split_scope(id)
  use info <- option.then(base_capability(base))
  case scope == "" || list.contains(info.scopes, scope) {
    True -> Some(info)
    False -> None
  }
}

fn split_scope(id: String) -> #(String, String) {
  case string.split_once(id, ".") {
    Ok(#(scope, base)) ->
      case is_inference_scope(scope) {
        True -> #(scope, base)
        False -> #("", id)
      }
    Error(_) -> #("", id)
  }
}

fn is_inference_scope(scope: String) -> Bool {
  list.contains(["us", "eu", "au", "jp", "in", "global", "us-gov"], scope)
}

fn base_capability(id: String) -> Option(Capability) {
  let standard = [types.Low, types.Medium, types.High]
  let maximum = list.append(standard, [types.Max])
  let extended = list.append(standard, [types.XHigh, types.Max])
  case id {
    "anthropic.claude-opus-4-5-20251101-v1:0" ->
      Some(Capability(Opus45, standard, ["eu", "global", "us"]))
    "anthropic.claude-opus-4-6-v1" ->
      Some(
        Capability(Adaptive(NoSampling), maximum, ["au", "eu", "global", "us"]),
      )
    "anthropic.claude-sonnet-4-6" ->
      Some(
        Capability(Adaptive(NoSampling), maximum, [
          "au",
          "eu",
          "global",
          "jp",
          "us",
        ]),
      )
    "anthropic.claude-opus-4-7" ->
      Some(
        Capability(Adaptive(NoSampling), extended, [
          "au",
          "eu",
          "global",
          "jp",
          "us",
        ]),
      )
    "anthropic.claude-opus-4-8" ->
      Some(
        Capability(Adaptive(NoSampling), extended, [
          "au",
          "eu",
          "global",
          "jp",
          "us-gov",
          "us",
        ]),
      )
    "anthropic.claude-opus-5" ->
      Some(
        Capability(Adaptive(NoSampling), extended, [
          "au",
          "eu",
          "global",
          "in",
          "us",
        ]),
      )
    "anthropic.claude-sonnet-5" ->
      Some(
        Capability(Adaptive(NoSampling), extended, [
          "au",
          "eu",
          "global",
          "in",
          "us",
        ]),
      )
    "anthropic.claude-opus-5-5" ->
      Some(
        Capability(Adaptive(NoSampling), extended, [
          "au",
          "eu",
          "global",
          "jp",
          "us",
        ]),
      )
    "anthropic.claude-sonnet-5-5" ->
      Some(
        Capability(Adaptive(NoSampling), extended, ["au", "eu", "global", "us"]),
      )
    "anthropic.claude-haiku-5-5" ->
      Some(
        Capability(Adaptive(NoSampling), extended, [
          "au",
          "eu",
          "global",
          "jp",
          "us",
        ]),
      )
    "anthropic.claude-fable-5" ->
      Some(Capability(Adaptive(Fable5Sampling), standard, ["global", "us"]))
    "anthropic.claude-fable-5-1" ->
      Some(Capability(Adaptive(Fable51Sampling), extended, ["global", "us"]))
    "anthropic.claude-mythos-5-1" ->
      Some(Capability(Adaptive(Fable51Sampling), extended, ["global", "us"]))
    "amazon.nova-2-lite-v1:0" ->
      Some(Capability(Nova, standard, ["eu", "global", "jp", "us"]))
    "openai.gpt-oss-120b-1:0" -> Some(Capability(OpenAI, standard, ["us-gov"]))
    "openai.gpt-oss-20b-1:0" -> Some(Capability(OpenAI, standard, ["us-gov"]))
    _ -> None
  }
}

// Do not inspect arbitrary ARN names for model-looking substrings. Only a
// foundation model ARN or a named system inference profile has known identity.
fn model_identity(model: String) -> Option(String) {
  case string.split(model, ":") {
    ["arn", partition, "bedrock", region, account, resource, ..version]
      if partition == "aws" || partition == "aws-cn" || partition == "aws-us-gov"
    ->
      arn_model_identity(
        region,
        account,
        string.join([resource, ..version], ":"),
      )
    _ ->
      case string.starts_with(model, "arn:") {
        True -> None
        False -> Some(model)
      }
  }
}

fn arn_model_identity(
  region: String,
  account: String,
  resource: String,
) -> Option(String) {
  use <- bool.guard(when: !valid_region(region), return: None)
  case string.split(resource, "/") {
    ["foundation-model", id] if account == "" ->
      case base_capability(id) {
        Some(_) -> Some(id)
        None -> None
      }
    ["inference-profile", id] -> inference_profile_identity(account, id)
    _ -> None
  }
}

fn inference_profile_identity(account: String, id: String) -> Option(String) {
  case valid_account(account), string.split_once(id, ".") {
    True, Ok(#(scope, _))
      if scope == "us"
      || scope == "eu"
      || scope == "au"
      || scope == "jp"
      || scope == "in"
      || scope == "global"
      || scope == "us-gov"
    -> Some(id)
    _, _ -> None
  }
}

// AWS Converse modelId ARN grammar: [a-z0-9-]{1,20}. This validates syntax,
// not regional model availability or account access.
fn valid_region(region: String) -> Bool {
  let size = string.code_unit_size(region)
  size >= 1
  && size <= 20
  && list.all(string.to_utf_codepoints(region), fn(codepoint) {
    let value = string.utf_codepoint_to_int(codepoint)
    value >= 97 && value <= 122 || value >= 48 && value <= 57 || value == 45
  })
}

fn valid_account(account: String) -> Bool {
  string.code_unit_size(account) == 12
  && list.all(string.to_utf_codepoints(account), fn(codepoint) {
    let value = string.utf_codepoint_to_int(codepoint)
    value >= 48 && value <= 57
  })
}
