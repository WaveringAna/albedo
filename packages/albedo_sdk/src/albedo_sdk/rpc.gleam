//// The kernel's host calls: a method and native arguments in, and
//// `{"ok": true, "value"}` or `{"ok": false, "code", "message"}` out.

import albedo_protect
import albedo_sdk/host
import albedo_sdk/settings
import albedo_sdk/settings_documents
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Hands each call to the route whose namespace prefixes its method.
pub fn handle(
  routes: List(host.Route),
  context: host.Context,
  method: String,
  args: Dynamic,
) -> String {
  dispatch(routes, context, method, args) |> reply
}

/// Like `handle`, but lets the caller attach `delivery_v1` to the envelope
/// after dispatch. The observer sees only whether the route succeeded.
pub fn handle_observed(
  routes: List(host.Route),
  context: host.Context,
  method: String,
  args: Dynamic,
  observe: fn(Bool) -> Option(Json),
) -> String {
  use <- observed_reply(observe)
  dispatch(routes, context, method, args)
}

fn dispatch(
  routes: List(host.Route),
  context: host.Context,
  method: String,
  args: Dynamic,
) -> Result(Json, #(String, String)) {
  let found =
    list.find(routes, fn(route) { string.starts_with(method, route.0 <> ".") })
  case found {
    Ok(#(_, run)) -> run(context, method, args)
    Error(_) -> Error(#("unavailable", "extension capability unavailable"))
  }
}

/// Decode an argument object with exactly the declared set of possible keys.
pub fn args(
  value: Dynamic,
  allowed: List(String),
  decoder: decode.Decoder(a),
  invalid: e,
) -> Result(a, e) {
  use _ <- result.try(fields(value, allowed, invalid))
  decode.run(value, decoder) |> result.replace_error(invalid)
}

/// Validate only the object shape when a caller decodes projections separately.
pub fn fields(
  value: Dynamic,
  allowed: List(String),
  invalid: e,
) -> Result(Nil, e) {
  use fields <- result.try(
    decode.run(value, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error(invalid),
  )
  case dict.keys(fields) |> list.all(list.contains(allowed, _)) {
    True -> Ok(Nil)
    False -> Error(invalid)
  }
}

/// Serialize a host-call result to the kernel envelope: ok and value on
/// success, or ok=false with code and message on failure.
pub fn reply(answer: Result(Json, #(String, String))) -> String {
  encode(answer, [])
}

/// Catch only observer exceptions. Retrying the route could repeat an effect.
@internal
pub fn observed_reply(
  observe: fn(Bool) -> Option(Json),
  run: fn() -> Result(Json, #(String, String)),
) -> String {
  let answer = run()
  case albedo_protect.rescue(fn() { observe(result.is_ok(answer)) }) {
    Ok(Some(data)) -> {
      let observed = encode(answer, [#("delivery_v1", data)])
      // Leave space for the host and sequence envelopes under the kernel's
      // 8 MiB packet limit. Re-encode only, never dispatch a second time.
      case string.code_unit_size(observed) > 8_388_608 - 16_384 {
        True -> reply(answer)
        False -> observed
      }
    }
    Ok(None) | Error(_) -> reply(answer)
  }
}

fn encode(
  answer: Result(Json, #(String, String)),
  extra: List(#(String, Json)),
) -> String {
  case answer {
    Ok(value) -> [#("ok", json.bool(True)), #("value", value), ..extra]
    Error(#(code, message)) -> [
      #("ok", json.bool(False)),
      #("code", json.string(error_code(code))),
      #("message", json.string(message)),
      ..extra
    ]
  }
  |> json.object
  |> json.to_string
}

/// The stable kernel error codes. An extension-specific failure retains
/// its diagnostic message and is reported as a failed operation.
fn error_code(code: String) -> String {
  case code {
    "invalid"
    | "unknown_method"
    | "unavailable"
    | "not_found"
    | "denied"
    | "conflict"
    | "moved"
    | "unauthorized"
    | "overloaded"
    | "storage"
    | "timeout"
    | "finished"
    | "image_unavailable" -> code
    "unknown" -> "not_found"
    "full" -> "overloaded"
    _ -> "failed"
  }
}

/// Read only the named string settings for a binding. Later sections
/// override earlier ones, including the legacy SSH defaults for remote.
pub fn settings_route(
  namespace: String,
  sections: List(String),
  keys: List(String),
) -> host.Route {
  settings_tables_route(namespace, sections, keys, [])
}

/// `settings_route` that also reads the named tables of strings
/// (`settings.map` fields), each answered as a JSON object.
pub fn settings_tables_route(
  namespace: String,
  sections: List(String),
  keys: List(String),
  tables: List(String),
) -> host.Route {
  #(namespace, fn(_, method, arguments) {
    use _ <- result.try(case method == namespace <> ".settings" {
      True -> Ok(Nil)
      False -> Error(#("unknown_method", "Unknown method: " <> method))
    })
    use _ <- result.try(
      fields(arguments, [], #("invalid", "expected no arguments")),
    )
    let invalid = fn(message) { #("invalid", message) }
    use document <- result.try(
      settings_documents.read(settings.home(), "extensions.json")
      |> result.map_error(invalid),
    )
    use values <- result.try(
      settings_values(sections, document)
      |> result.map_error(invalid),
    )
    let read = fn(fields, key, decoder, kind) {
      case dict.get(values, key) {
        Error(Nil) -> Ok(fields)
        Ok(raw) ->
          decode.run(raw, decoder)
          |> result.map(fn(value) { [#(key, value), ..fields] })
          |> result.replace_error(#(
            "invalid",
            namespace <> "." <> key <> " must be " <> kind,
          ))
      }
    }
    let table =
      decode.dict(decode.string, decode.string)
      |> decode.map(fn(table) {
        dict.to_list(table)
        |> list.map(fn(entry) { #(entry.0, json.string(entry.1)) })
        |> json.object
      })
    use strings <- result.try(
      list.try_fold(keys, [], fn(fields, key) {
        read(fields, key, decode.map(decode.string, json.string), "a string")
      }),
    )
    list.try_fold(tables, strings, fn(fields, key) {
      read(fields, key, table, "a table of strings")
    })
    |> result.map(json.object)
  })
}

fn settings_values(
  sections: List(String),
  document: Dynamic,
) -> Result(dict.Dict(String, Dynamic), String) {
  list.try_fold(sections, dict.new(), fn(values, section) {
    let decoder =
      decode.optional_field(
        section,
        None,
        decode.optional(decode.dict(decode.string, decode.dynamic)),
        decode.success,
      )
    case decode.run(document, decoder) {
      Ok(None) -> Ok(values)
      Ok(Some(fields)) -> Ok(dict.merge(values, fields))
      Error(_) -> Error(section <> " settings must be an object")
    }
  })
}
