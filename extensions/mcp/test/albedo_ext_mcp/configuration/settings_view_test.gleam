//// Redacted MCP server auth view bounds `scope` and `step_up` to the OpenAPI
//// 4096-character limit so verbose OAuth providers (such as Cloudflare's 250+
//// scopes) cannot make GET /api/settings/mcp fail with 503.

import albedo_ext_mcp/configuration/settings_view
import gleam/dynamic
import gleam/dynamic/decode
import gleam/list
import gleam/string

fn http_server() -> dynamic.Dynamic {
  dynamic.properties([
    #(dynamic.string("type"), dynamic.string("http")),
    #(dynamic.string("url"), dynamic.string("https://mcp.cloudflare.com/mcp")),
  ])
}

fn secret_with_oauth(scope: String, step_up: String) -> dynamic.Dynamic {
  dynamic.properties([
    #(
      dynamic.string("oauth"),
      dynamic.properties([
        #(dynamic.string("state"), dynamic.string("signed_in")),
        #(dynamic.string("label"), dynamic.string("mcp.cloudflare.com")),
        #(dynamic.string("scope"), dynamic.string(scope)),
        #(dynamic.string("stepUp"), dynamic.string(step_up)),
      ]),
    ),
  ])
}

fn auth_field(view: dynamic.Dynamic, key: String) -> String {
  let assert Ok(value) =
    decode.run(view, decode.at(["auth", key], decode.string))
  value
}

pub fn short_scope_is_preserved_test() -> Nil {
  let scope = "offline_access user:read account:read"
  let assert Ok(view) =
    settings_view.server(http_server(), secret_with_oauth(scope, "admin:write"))

  assert auth_field(view, "scope") == scope
  assert auth_field(view, "step_up") == "admin:write"
}

pub fn oversized_scope_is_bounded_on_word_boundary_test() -> Nil {
  let scope =
    list.repeat("account-firewall-access-rules.read", 200) |> string.join(" ")
  assert string.length(scope) > 4096

  let assert Ok(view) =
    settings_view.server(http_server(), secret_with_oauth(scope, scope))

  let rendered_scope = auth_field(view, "scope")
  let rendered_step_up = auth_field(view, "step_up")
  assert string.length(rendered_scope) <= 4096
  assert string.length(rendered_step_up) <= 4096
  assert string.ends_with(rendered_scope, "account-firewall-access-rules.read")
}

pub fn a_scope_ending_at_the_limit_is_kept_test() -> Nil {
  let kept = string.repeat("a", 4000) <> " " <> string.repeat("b", 95)
  let scope = kept <> " c"
  let assert Ok(view) =
    settings_view.server(http_server(), secret_with_oauth(scope, scope))

  assert auth_field(view, "scope") == kept
  assert auth_field(view, "step_up") == kept
}

pub fn oversized_scope_without_spaces_is_clipped_test() -> Nil {
  let scope = string.repeat("a", 5000)
  let assert Ok(view) =
    settings_view.server(http_server(), secret_with_oauth(scope, scope))

  assert string.length(auth_field(view, "scope")) == 4096
  assert string.length(auth_field(view, "step_up")) == 4096
}
