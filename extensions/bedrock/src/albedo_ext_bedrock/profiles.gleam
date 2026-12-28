//// Inference profile ARNs and the catalogued model behind each. A foundation
//// model ARN and a system inference profile ARN name their model; an
//// application inference profile ARN names none, so GetInferenceProfile
//// resolves it once and the answer is kept in
//// `$ALBEDO_HOME/bedrock-inference-profiles.json`.
//// Cache read-modify-write is unlocked; concurrent saves can lose an entry.

import albedo_ext_bedrock/converse_wire
import albedo_ext_bedrock/generated/control
import albedo_ext_bedrock/wire
import albedo_file
import albedo_http/buffered
import albedo_model as types
import albedo_process/memo
import albedo_sdk/http
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The id models.dev's `amazon-bedrock` namespace lists `model` under: a
/// foundation model ARN's model, a system inference profile ARN's profile
/// id, the model an application inference profile resolved to, or a plain
/// id as it is.
pub fn catalogued_id(home: String, model: String) -> Option(String) {
  case arn(model) {
    Error(Nil) -> Some(model)
    Ok(Arn(resource: "foundation-model", id:, ..))
    | Ok(Arn(resource: "inference-profile", id:, ..)) -> Some(id)
    Ok(Arn(resource: "application-inference-profile", ..)) ->
      saved(home, model) |> option.from_result
    Ok(_) -> None
  }
}

/// How long a failed resolution is not retried.
const retry_after_ms = 600_000

/// Application inference profile ARNs whose resolution failed lately.
fn failures() -> memo.Memo(Nil) {
  memo.new(
    "bedrock/profile_failures",
    decode.optional(decode.dynamic)
      |> decode.then(fn(value) {
        case value {
          None -> decode.success(Nil)
          Some(_) -> decode.failure(Nil, "Nil")
        }
      }),
  )
}

/// Resolves `model` when it is an application inference profile not yet
/// resolved. AWS requires `bedrock:GetInferenceProfile` to invoke one, so the
/// credentials that invoke it may ask; `auth` is called only then. A failure
/// leaves it unresolved and is not asked again for ten minutes.
pub fn resolve(
  home: String,
  model: String,
  auth: fn() -> Result(wire.Auth, String),
  now: Int,
) -> Nil {
  case arn(model), saved(home, model) {
    Ok(Arn(resource: "application-inference-profile", partition:, region:, ..)),
      Error(Nil)
    -> resolve_profile(home, model, partition, region, auth, now)
    _, _ -> Nil
  }
}

fn resolve_profile(
  home: String,
  model: String,
  partition: String,
  region: String,
  auth: fn() -> Result(wire.Auth, String),
  now: Int,
) -> Nil {
  case memo.get(failures(), model) {
    Ok(Nil) -> Nil
    Error(Nil) ->
      case
        auth()
        |> result.replace_error(Nil)
        |> result.try(ask(model, partition, region, _, now))
      {
        Ok(id) -> {
          memo.remove(failures(), model)
          save(home, model, id)
        }
        Error(Nil) -> memo.put_for(failures(), model, Nil, for: retry_after_ms)
      }
  }
}

type Arn {
  Arn(partition: String, region: String, resource: String, id: String)
}

fn arn(model: String) -> Result(Arn, Nil) {
  case string.split(model, ":") {
    ["arn", partition, "bedrock", region, _account, resource, ..version] -> {
      use #(kind, id) <- result.try(string.split_once(
        string.join([resource, ..version], ":"),
        "/",
      ))
      Ok(Arn(partition, region, kind, id))
    }
    _ -> Error(Nil)
  }
}

/// GetInferenceProfile on the control plane, answered with the foundation
/// model its first route invokes.
fn ask(
  model: String,
  partition: String,
  region: String,
  auth: wire.Auth,
  now: Int,
) -> Result(String, Nil) {
  let host =
    "bedrock."
    <> region
    <> case partition {
      "aws-cn" -> ".amazonaws.com.cn"
      _ -> ".amazonaws.com"
    }
  let path = "/inference-profiles/" <> converse_wire.path_segment(model)
  let headers = case auth {
    wire.Bearer(key) -> [#("authorization", "Bearer " <> key)]
    wire.SigV4(credentials) ->
      wire.signed_headers(
        credentials,
        method: "GET",
        region:,
        service: "bedrock",
        host:,
        path:,
        body: "",
        at: now,
      )
  }
  use #(status, _, body) <- result.try(
    http.get_with_headers(
      "https://" <> host <> path,
      headers,
      buffered.Timeouts(10_000, 5000),
    )
    |> result.replace_error(Nil),
  )
  use <- bool.guard(status != 200, Error(Nil))
  use text <- result.try(bit_array.to_string(body))
  use profile <- result.try(
    json.parse(text, control.inference_profile_response_decoder())
    |> result.replace_error(Nil),
  )
  use first <- result.try(list.first(profile.models))
  case arn(first.model_arn) {
    Ok(Arn(resource: "foundation-model", id:, ..)) -> Ok(id)
    _ -> Error(Nil)
  }
}

pub fn saved(home: String, arn: String) -> Result(String, Nil) {
  use value <- result.try(dict.get(
    result.unwrap(read_saved(home), dict.new()),
    arn,
  ))
  case decode.run(value, decode.string) {
    Ok(model) if model != "" -> Ok(model)
    _ -> Error(Nil)
  }
}

pub fn save(home: String, arn: String, model: String) -> Nil {
  case read_saved(home) {
    Error(Nil) -> Nil
    Ok(saved) -> {
      let entries =
        saved
        |> dict.map_values(fn(_, value) { types.encode_value(value) })
        |> dict.insert(arn, json.string(model))
        |> dict.to_list
        |> json.object
        |> json.to_string
      let _written =
        albedo_file.write_private(
          albedo_file.join(home, "bedrock-inference-profiles.json"),
          <<entries:utf8>>,
        )
      Nil
    }
  }
}

fn read_saved(home: String) -> Result(dict.Dict(String, Dynamic), Nil) {
  use content <- result.try(
    albedo_file.read_optional(albedo_file.join(
      home,
      "bedrock-inference-profiles.json",
    )),
  )
  case content {
    None -> Ok(dict.new())
    Some(bytes) ->
      Ok(
        json.parse_bits(bytes, decode.dict(decode.string, decode.dynamic))
        |> result.unwrap(dict.new()),
      )
  }
}
