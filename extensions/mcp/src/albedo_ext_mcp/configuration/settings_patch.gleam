//// Merge one server's public and secret changes without publishing either.

import albedo_ext_mcp/configuration/settings_view
import albedo_ext_mcp/oauth/oauth_protocol as protocol
import albedo_protect
import albedo_sdk/settings/patch.{type Object, type Refusal, Null, Present}
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/result

/// A URL a change sets must be one albedo opens; a saved one it leaves as
/// it is need only be an http or https URL.
fn new_url(changed: Object) -> Result(Nil, Refusal) {
  case dict.get(changed, "url") |> result.map(decode.run(_, decode.string)) {
    Ok(Ok(url)) if url != "" ->
      patch.ensure(protocol.url_allowed(url), #(
        400,
        "invalid_request",
        protocol.url_refusal,
      ))
    _ -> Ok(Nil)
  }
}

/// Public and secret environment or header maps cannot name the same
/// entry. A definition holds at most one bearer source.
pub fn server(
  change: Dynamic,
  prior: Dynamic,
  secrets: Dynamic,
  signed_out: fn(Dynamic) -> Dynamic,
) -> Result(#(Object, Object), Refusal) {
  use change <- result.try(patch.fields_of(
    change,
    list.map(settings_view.mcp_fields(), fn(name) { name.0 })
      |> list.append(["environment", "headers", "secrets"]),
  ))
  use prior <- result.try(patch.object_or_invalid(prior))
  let changed = patch.translate(change, settings_view.mcp_fields())
  use _ <- result.try(new_url(changed))
  let public = dict.merge(prior, changed)
  // A server without a ceiling leaves it out, so a null one removes it.
  let public = case dict.get(public, "maxCallTimeoutMs") == Ok(patch.null()) {
    True -> dict.delete(public, "maxCallTimeoutMs")
    False -> public
  }
  // A server without a pinned protocol version leaves it out, so a null one
  // removes it.
  let public = case dict.get(public, "protocolVersion") == Ok(patch.null()) {
    True -> dict.delete(public, "protocolVersion")
    False -> public
  }
  use secret_patch <- result.try(patch.section(change, "secrets"))
  use _ <- result.try(
    patch.fields(secret_patch, [
      "bearer_token", "environment", "headers", "oauth", "oauth_client",
    ]),
  )
  use #(public, secrets) <- result.try(
    list.try_fold(
      [#("environment", "env"), #("headers", "headers")],
      #(public, secrets),
      fn(acc, names) {
        let #(public, secrets) = acc
        let #(wire, stored) = names
        let public_changes = patch.get_or(change, wire, patch.empty())
        let secret_changes = patch.get_or(secret_patch, wire, patch.empty())
        use prior_sources <- result.try(patch.section(public, stored))
        use sources <- result.try(source_choices(prior_sources, public_changes))
        use secrets <- result.try(patch.object_or_invalid(secrets))
        use prior_saved <- result.try(patch.section(secrets, stored))
        use saved <- result.try(secret_choices(prior_saved, secret_changes))
        let public_names = set_names(public_changes)
        let secret_names = set_names(secret_changes)
        use _ <- result.try(patch.ensure(
          !list.any(public_names, list.contains(secret_names, _)),
          patch.invalid(),
        ))
        Ok(#(
          dict.insert(
            public,
            stored,
            patch.dynamic_of(dict.drop(sources, secret_names)),
          ),
          patch.dynamic_of(dict.insert(
            secrets,
            stored,
            patch.dynamic_of(dict.drop(saved, public_names)),
          )),
        ))
      },
    ),
  )
  use secrets <- result.try(patch.object_or_invalid(secrets))
  use #(public, secrets) <- result.try(
    case dict.get(secret_patch, "bearer_token") |> result.map(patch.classify) {
      Error(Nil) -> Ok(#(public, secrets))
      Ok(Null) -> Ok(#(public, dict.delete(secrets, "bearerToken")))
      Ok(Present(token)) -> {
        use _ <- result.try(patch.text(token, 1, 16_384))
        Ok(#(
          dict.delete(public, "bearerTokenEnvVar"),
          dict.insert(secrets, "bearerToken", token),
        ))
      }
    },
  )
  use secrets <- result.try(
    case
      decode.run(
        patch.get_or(change, "bearer_token_env_var", patch.null()),
        decode.string,
      )
    {
      Ok(_) -> {
        use _ <- result.try(patch.ensure(
          patch.get_or(secret_patch, "bearer_token", patch.null())
            == patch.null(),
          patch.invalid(),
        ))
        Ok(dict.delete(secrets, "bearerToken"))
      }
      Error(_) -> Ok(secrets)
    },
  )
  use secrets <- result.try(oauth_choices(secrets, secret_patch, signed_out))
  use _ <- result.try(validate_mcp_transport(public, secrets))
  use _ <- result.try(case dict.get(public, "startupTimeoutMs") {
    Ok(millis) -> patch.counter(millis, 1, 300_000)
    Error(Nil) -> Ok(Nil)
  })
  Ok(#(public, secrets))
}

fn validate_mcp_transport(
  public: Object,
  secrets: Object,
) -> Result(Nil, #(Int, String, String)) {
  let absent = fn(fields, name) {
    patch.get_or(fields, name, patch.null()) == patch.null()
  }
  let none = fn(fields, name) {
    use found <- result.try(patch.section(fields, name))
    patch.ensure(dict.is_empty(found), patch.invalid())
  }
  let oauth = case dict.get(public, "oauth") {
    Ok(value) -> decode.run(value, decode.bool) |> result.unwrap(True)
    Error(Nil) -> True
  }
  case dict.get(public, "type") |> result.map(patch.text_of) {
    Ok(Ok("http")) -> {
      use _ <- result.try(patch.ensure(
        oauth || absent(public, "protocolVersion"),
        patch.invalid(),
      ))
      use _ <- result.try(patch.ensure(
        absent(public, "command"),
        patch.invalid(),
      ))
      use _ <- result.try(patch.ensure(absent(public, "cwd"), patch.invalid()))
      use _ <- result.try(patch.ensure(
        absent(public, "socket"),
        patch.invalid(),
      ))
      use _ <- result.try(patch.ensure(
        patch.get_or(public, "args", dynamic.list([])) == dynamic.list([]),
        patch.invalid(),
      ))
      none(public, "env")
    }
    Ok(Ok("stdio")) -> {
      use _ <- result.try(patch.ensure(
        absent(public, "protocolVersion"),
        patch.invalid(),
      ))
      use _ <- result.try(patch.ensure(absent(public, "url"), patch.invalid()))
      use _ <- result.try(patch.ensure(
        absent(public, "socket"),
        patch.invalid(),
      ))
      use _ <- result.try(patch.ensure(
        absent(public, "bearerTokenEnvVar"),
        patch.invalid(),
      ))
      use _ <- result.try(none(public, "headers"))
      use _ <- result.try(none(secrets, "headers"))
      patch.ensure(absent(secrets, "bearerToken"), patch.invalid())
    }
    Ok(Ok("socket")) -> {
      use _ <- result.try(patch.ensure(
        absent(public, "protocolVersion"),
        patch.invalid(),
      ))
      use _ <- result.try(patch.ensure(
        absent(public, "command"),
        patch.invalid(),
      ))
      use _ <- result.try(patch.ensure(absent(public, "cwd"), patch.invalid()))
      use _ <- result.try(patch.ensure(
        patch.get_or(public, "args", dynamic.list([])) == dynamic.list([]),
        patch.invalid(),
      ))
      use _ <- result.try(patch.ensure(absent(public, "url"), patch.invalid()))
      use _ <- result.try(patch.ensure(
        absent(public, "bearerTokenEnvVar"),
        patch.invalid(),
      ))
      use _ <- result.try(none(public, "env"))
      use _ <- result.try(none(public, "headers"))
      use _ <- result.try(none(secrets, "headers"))
      patch.ensure(absent(secrets, "bearerToken"), patch.invalid())
    }
    _ -> Error(patch.invalid())
  }
}

/// `oauth: null` signs the server out, keeping what it asked for. A sign-in
/// itself only comes from the daemon's sign-in flow. `oauth_client` is a
/// client id and secret the user registered with the server's authorization
/// server, and the issuer of that server when the user names it, or null to
/// forget it. A client saved without an issuer has none written for it.
fn oauth_choices(
  secrets: Object,
  secret_patch: Object,
  signed_out: fn(Dynamic) -> Dynamic,
) -> Result(Object, Refusal) {
  use signed <- result.try(
    case dict.get(secret_patch, "oauth") |> result.map(patch.classify) {
      Error(Nil) -> Ok(secrets)
      Ok(Null) ->
        case dict.get(secrets, "oauth") {
          Ok(record) ->
            albedo_protect.attempt(fn() { signed_out(record) })
            |> result.map(dict.insert(secrets, "oauth", _))
            |> result.replace_error(patch.invalid())
          Error(Nil) -> Ok(secrets)
        }
      Ok(Present(_)) -> Error(patch.invalid())
    },
  )
  case dict.get(secret_patch, "oauth_client") |> result.map(patch.classify) {
    Error(Nil) -> Ok(signed)
    Ok(Null) -> Ok(dict.delete(signed, "oauthClient"))
    Ok(Present(client)) -> {
      use client <- result.try(
        patch.fields_of(client, ["client_id", "client_secret", "issuer"]),
      )
      use id <- result.try(
        dict.get(client, "client_id") |> result.replace_error(patch.invalid()),
      )
      use _ <- result.try(patch.text(id, 1, 1024))
      let secret = patch.get_or(client, "client_secret", patch.null())
      use _ <- result.try(patch.nullable_text(secret, 4096))
      let issuer = patch.get_or(client, "issuer", patch.null())
      use _ <- result.try(patch.nullable_text(issuer, 2048))
      let saved = [#("clientId", id), #("clientSecret", secret)]
      let saved = case issuer == patch.null() {
        True -> saved
        False -> [#("issuer", issuer), ..saved]
      }
      Ok(dict.insert(
        signed,
        "oauthClient",
        patch.dynamic_of(dict.from_list(saved)),
      ))
    }
  }
}

/// Saved environment or header sources with a patch's changes: a literal
/// value, or the name of a daemon environment variable. A null patch clears
/// them all.
fn source_choices(prior: Object, changes: Dynamic) -> Result(Object, Refusal) {
  use <- bool.guard(changes == patch.null(), Ok(dict.new()))
  use changes <- result.try(patch.object_or_invalid(changes))
  dict.fold(changes, Ok(prior), fn(acc, name, value) {
    use sources <- result.try(acc)
    case value == patch.null() {
      True -> Ok(dict.delete(sources, name))
      False -> {
        use value <- result.try(patch.fields_of(value, ["source", "value"]))
        use text_value <- result.try(
          dict.get(value, "value") |> result.replace_error(patch.invalid()),
        )
        use _ <- result.try(patch.text(text_value, 0, 16_384))
        use source <- result.try(
          case dict.get(value, "source") |> result.map(patch.text_of) {
            Ok(Ok("literal")) -> Ok(text_value)
            Ok(Ok("env")) ->
              Ok(patch.dynamic_of(dict.from_list([#("env", text_value)])))
            _ -> Error(patch.invalid())
          },
        )
        Ok(dict.insert(sources, name, source))
      }
    }
  })
}

/// Saved secret values with a patch's changes. A null patch clears them all.
fn secret_choices(prior: Object, changes: Dynamic) -> Result(Object, Refusal) {
  use <- bool.guard(changes == patch.null(), Ok(dict.new()))
  use changes <- result.try(patch.object_or_invalid(changes))
  dict.fold(changes, Ok(prior), fn(acc, name, value) {
    use saved <- result.try(acc)
    case value == patch.null() {
      True -> Ok(dict.delete(saved, name))
      False -> {
        use _ <- result.try(patch.text(value, 0, 16_384))
        Ok(dict.insert(saved, name, value))
      }
    }
  })
}

/// The names a patch map sets to a value rather than null.
fn set_names(changes: Dynamic) -> List(String) {
  case patch.object_or_invalid(changes) {
    Ok(changes) ->
      dict.filter(changes, fn(_, value) { value != patch.null() }) |> dict.keys
    Error(_) -> []
  }
}
