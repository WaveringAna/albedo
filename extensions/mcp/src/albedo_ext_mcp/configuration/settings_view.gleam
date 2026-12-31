//// Redacted server settings for the HTTP group and composition discovery.

import albedo_bytes/scalars
import albedo_clock
import albedo_sdk/settings
import albedo_sdk/settings/view.{type Error, InvalidValue}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/result
import gleam/string

/// Read configured MCP server names and their enabled flags, sorted by name.
/// A definition without `enabled` is enabled. Storage and object-decoding
/// failures return an error.
pub fn definitions(home: String) -> Result(List(#(String, Bool)), String) {
  use section <- result.try(settings.read_extension_section(home, "mcp"))
  use servers <- result.try(
    view.section_fields(section, "servers")
    |> result.replace_error("invalid MCP server definitions"),
  )
  use entries <- result.map(
    dict.to_list(servers)
    |> list.try_map(fn(entry) {
      decode.run(
        entry.1,
        decode.optional_field("enabled", True, decode.bool, decode.success),
      )
      |> result.map(fn(enabled) { #(entry.0, enabled) })
      |> result.replace_error("invalid MCP server definition: " <> entry.0)
    }),
  )
  list.sort(entries, fn(a, b) { string.compare(a.0, b.0) })
}

type Source {
  Literal(String)
  Environment(Dynamic)
}

pub fn server(raw: Dynamic, secret: Dynamic) -> Result(Dynamic, Error) {
  use definition <- result.try(
    view.fields(raw) |> result.replace_error(InvalidValue),
  )
  use transport <- result.try(
    dict.get(definition, "type") |> result.replace_error(InvalidValue),
  )
  let defaults =
    dict.from_list([
      #("enabled", dynamic.bool(True)),
      #("transport", transport),
      #("socket", view.null()),
      #("channel", dynamic.bool(False)),
      #("command", view.null()),
      #("arguments", dynamic.list([])),
      #("cwd", view.null()),
      #("url", view.null()),
      #("bearer_token_env_var", view.null()),
      #("oauth", dynamic.bool(True)),
      #("enabled_tools", view.null()),
      #("disabled_tools", dynamic.list([])),
      #("startup_timeout_ms", dynamic.int(20_000)),
      #("call_timeout_ms", dynamic.int(60_000)),
      #("max_call_timeout_ms", view.null()),
      #("protocol_version", view.null()),
    ])
  let public =
    list.fold(mcp_fields(), defaults, fn(public, name) {
      case dict.get(definition, name.1) {
        Ok(saved) -> dict.insert(public, name.0, saved)
        Error(_) -> public
      }
    })
  use environment <- result.try(source_view(definition, "env"))
  use headers <- result.try(source_view(definition, "headers"))
  use secret_fields <- result.try(
    view.fields(secret) |> result.replace_error(InvalidValue),
  )
  use secret_environment <- result.try(view.section_fields(secret_fields, "env"))
  use secret_headers <- result.try(view.section_fields(secret_fields, "headers"))
  Ok(
    view.object(
      list.append(dict.to_list(public), [
        #("environment", environment),
        #("headers", headers),
        #("auth", auth_view(secret_fields)),
        #(
          "secret_presence",
          view.object([
            #(
              "bearer_token",
              dynamic.bool(dict.has_key(secret_fields, "bearerToken")),
            ),
            #("environment", sorted_names(secret_environment)),
            #("headers", sorted_names(secret_headers)),
          ]),
        ),
      ]),
    ),
  )
}

/// The most Unicode scalars the OpenAPI document allows in `scope` and
/// `step_up` of MCPAuth.
const max_scope_scalars = 4096

/// The scope at `key`, cut after the last whole scope token that fits. Some
/// servers, such as Cloudflare's, grant hundreds of scopes, and a longer value
/// would fail the whole settings response.
fn bounded_scope(record: Dynamic, key: String) -> Dynamic {
  decode.run(record, decode.at([key], decode.string))
  |> result.map(fn(scope) { dynamic.string(clip_scope(scope)) })
  |> result.unwrap(view.null())
}

fn clip_scope(scope: String) -> String {
  // One scalar past the limit shows whether the last token ends at it.
  let read = scalars.take(scope, max_scope_scalars + 1)
  use <- bool.guard(
    when: scalars.length(read) <= max_scope_scalars,
    return: scope,
  )
  case string.split(read, " ") |> list.reverse {
    [_, ..whole] if whole != [] -> list.reverse(whole) |> string.join(" ")
    _ -> scalars.take(scope, max_scope_scalars)
  }
}

/// A server's OAuth sign-in as clients show it: `none` until the server asks
/// for one, then `needs_sign_in`, `signed_in` or `signed_out`. A signed-in
/// server that asked for a wider scope also names it in `step_up`, and a
/// configured client bound to an authorization server names its issuer in
/// `client_issuer`. Tokens and client secrets never appear.
fn auth_view(secret: Dict(String, Dynamic)) -> Dynamic {
  let text = fn(record, key) {
    decode.run(record, decode.at([key], decode.string))
    |> result.map(dynamic.string)
    |> result.unwrap(view.null())
  }
  let registered =
    dict.get(secret, "oauth")
    |> result.try(fn(record) {
      decode.run(record, decode.at(["registration", "clientId"], decode.string))
      |> result.replace_error(Nil)
    })
  let client = case dict.has_key(secret, "oauthClient"), registered {
    True, _ -> dynamic.string("configured")
    False, Ok(_) -> dynamic.string("registered")
    False, Error(_) -> view.null()
  }
  let client_issuer = case dict.get(secret, "oauthClient") {
    Ok(configured) -> text(configured, "issuer")
    Error(Nil) -> view.null()
  }
  case dict.get(secret, "oauth") {
    Error(_) ->
      view.object([
        #("state", dynamic.string("none")),
        #("account", view.null()),
        #("expires_at", view.null()),
        #("scope", view.null()),
        #("step_up", view.null()),
        #("reason", view.null()),
        #("client", client),
        #("client_issuer", client_issuer),
      ])
    Ok(record) -> {
      let state =
        decode.run(record, decode.at(["state"], decode.string))
        |> result.unwrap("needs_sign_in")
      let expires = case
        state,
        decode.run(record, decode.at(["expires"], decode.int))
      {
        "signed_in", Ok(ms) -> dynamic.string(albedo_clock.format_rfc3339(ms))
        _, _ -> view.null()
      }
      view.object([
        #("state", dynamic.string(state)),
        #("account", case state {
          "signed_in" -> text(record, "label")
          _ -> view.null()
        }),
        #("expires_at", expires),
        #("scope", bounded_scope(record, "scope")),
        #("step_up", bounded_scope(record, "stepUp")),
        #("reason", text(record, "reason")),
        #("client", client),
        #("client_issuer", client_issuer),
      ])
    }
  }
}

fn source_view(
  definition: Dict(String, Dynamic),
  key: String,
) -> Result(Dynamic, Error) {
  use sources <- result.try(view.section_fields(definition, key))
  let decoder =
    decode.one_of(decode.string |> decode.map(Literal), [
      {
        use name <- decode.field("env", decode.dynamic)
        decode.success(Environment(name))
      },
    ])
  use sources <- result.try(
    list.try_map(dict.to_list(sources), fn(entry) {
      use source <- result.try(
        decode.run(entry.1, decoder) |> result.replace_error(InvalidValue),
      )
      let #(kind, text) = case source {
        Literal(text) -> #("literal", dynamic.string(text))
        Environment(name) -> #("env", name)
      }
      Ok(#(
        entry.0,
        view.object([#("source", dynamic.string(kind)), #("value", text)]),
      ))
    }),
  )
  Ok(view.object(sources))
}

fn sorted_names(fields: Dict(String, Dynamic)) -> Dynamic {
  fields
  |> dict.keys
  |> list.sort(string.compare)
  |> list.map(dynamic.string)
  |> dynamic.list
}

pub fn mcp_fields() -> List(#(String, String)) {
  [
    #("enabled", "enabled"),
    #("transport", "type"),
    #("socket", "socket"),
    #("channel", "channel"),
    #("command", "command"),
    #("arguments", "args"),
    #("cwd", "cwd"),
    #("url", "url"),
    #("bearer_token_env_var", "bearerTokenEnvVar"),
    #("oauth", "oauth"),
    #("enabled_tools", "enabledTools"),
    #("disabled_tools", "disabledTools"),
    #("startup_timeout_ms", "startupTimeoutMs"),
    #("call_timeout_ms", "callTimeoutMs"),
    #("max_call_timeout_ms", "maxCallTimeoutMs"),
    #("protocol_version", "protocolVersion"),
  ]
}
