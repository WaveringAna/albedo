//// Each settings patch fault answers one fixed refusal. A patch is checked in
//// a fixed order, so these cases also pin which fault a patch with several
//// reports. Each case runs on its own disposable home, with no daemon.

import albedo/platform/settings/composition
import albedo/platform/settings/live_output
import albedo/platform/settings/settings.{
  Capabilities, DeclaredSettings, Extensions, MCP, Models, Providers, UI,
}
import albedo_env
import albedo_ext_mcp
import albedo_ext_mcp/servers/servers
import albedo_file
import albedo_sdk/extension
import albedo_sdk/key_environment
import albedo_sdk/mcp_check
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleeunit/should

const invalid = #(400, "invalid_request", "invalid settings candidate")

const unpublished = #(
  503,
  "settings_unavailable",
  "Albedo could not complete the settings request.",
)

const config =
  "{
  \"active\": \"a\",
  \"providers\": {
    \"a\": {\"extension\": \"openai\", \"model\": \"m\",
      \"baseUrl\": \"http://127.0.0.1:1/v1\", \"protocol\": \"chat_completions\",
      \"accountId\": \"k1\"},
    \"b\": {\"extension\": \"bedrock\", \"model\": \"f\",
      \"protocol\": \"chat_completions\"},
    \"c\": {\"extension\": \"bedrock\", \"model\": \"f\",
      \"protocol\": \"chat_completions\", \"apiKey\": \"legacy-key\"}
  }
}"

const creds =
  "{
  \"accounts\": {
    \"openai\": [{\"type\": \"key\", \"apiKey\": \"sk-one\",
      \"endpoint\": \"http://127.0.0.1:1/v1\", \"label\": \"one\",
      \"_albedo_account_id\": \"k1\"}],
    \"codex\": {\"type\": \"oauth\", \"_albedo_account_id\": \"o1\"}
  },
  \"mcp\": {\"web\": {\"bearerToken\": \"secret\"}}
}"

const extensions =
  "{
  \"enabled\": {\"x\": true},
  \"raisedCaps\": {\"m1\": true},
  \"mcp\": {\"servers\": {
    \"local\": {\"type\": \"stdio\", \"command\": \"echo\"},
    \"web\": {\"type\": \"http\", \"url\": \"https://example.test/mcp\"}
  }}
}"

/// A profile of the one extension here that cannot chat.
const scorer =
  "{\"extension\": \"scorer\", \"model\": \"w\",
  \"protocol\": \"chat_completions\"}"

/// A patch to one group and the refusal it must answer.
type Case {
  Case(group: settings.Group, patch: String, refusal: settings.Refusal)
}

pub fn malformed_patches_answer_their_refusal_test() -> Nil {
  [
    Case(UI, "{\"tools\": 1}", invalid),
    Case(UI, "{\"web_allow\": \"a\"}", invalid),
    Case(UI, "{\"live_output\": \"fast\"}", invalid),
    Case(UI, "{\"live_output\": null}", invalid),
    Case(UI, "[1]", invalid),
    Case(Models, "{\"raised_caps\": [1]}", unpublished),
    Case(Models, "{\"raised_caps\": {\"m\": 1}, \"compact_at\": 3}", invalid),
    Case(Models, "{\"compact_at\": {\"m\": 0}}", invalid),
    Case(Extensions, "{\"defaults\": null}", unpublished),
    Case(Extensions, "{\"defaults\": {\"z\": \"yes\"}}", invalid),
    Case(Extensions, "{\"defaults\": {\"conflict\": true}}", #(
      400,
      "selection_conflict",
      "choose one",
    )),
    Case(DeclaredSettings, "{}", #(
      400,
      "invalid_request",
      "Include a values object with the settings to change, grouped by section name.",
    )),
    Case(Capabilities, "{\"choices\": \"changed\"}", #(
      409,
      "catalog_changed",
      "catalog changed",
    )),
    Case(Capabilities, "{\"choices\": \"long\"}", invalid),
    Case(Capabilities, "{\"choices\": \"big\"}", #(
      409,
      "settings_capacity",
      "capability preferences exceed their saved byte limit",
    )),
    Case(Providers, "{\"profiles\": [1]}", unpublished),
    Case(Providers, "{\"profiles\": {\"b\": {\"nope\": 1}}}", invalid),
    Case(Providers, "{\"profiles\": {\"b\": {\"effort\": \"\"}}}", invalid),
    Case(Providers, "{\"renames\": {\"a\": \"z\", \"b\": \"z\"}}", #(
      400,
      "invalid_request",
      "two profiles cannot take one name",
    )),
    Case(Providers, "{\"renames\": {\"q\": \"z\"}}", #(
      409,
      "unknown_profile",
      "no profile is named q",
    )),
    Case(Providers, "{\"renames\": {\"q\": 7, \"a\": \"b\"}}", #(
      409,
      "profile_exists",
      "a profile is already named b",
    )),
    Case(Providers, "{\"default_profile\": \"zz\"}", #(
      409,
      "invalid_default_profile",
      "replace or clear the selected profile",
    )),
    Case(
      Providers,
      "{\"profiles\": {\"lines\": "
        <> scorer
        <> "}, \"default_profile\": \"lines\"}",
      #(
        409,
        "invalid_default_profile",
        "lines cannot chat, so it cannot be the default",
      ),
    ),
    Case(Providers, "{\"profiles\": {\"a\": " <> scorer <> "}}", #(
      409,
      "invalid_default_profile",
      "a cannot chat, so it cannot be the default",
    )),
    Case(Providers, "{\"profiles\": {\"b\": {\"account_ids\": []}}}", #(
      400,
      "invalid_request",
      "account_ids must contain at least one account ID. Send null to clear the list.",
    )),
    Case(
      Providers,
      "{\"profiles\": {\"b\": {\"account_id\": \"k1\", \"account_ids\": [\"k1\"]}}}",
      #(
        400,
        "credential_conflict",
        "Set account_id to null when selecting an account rotation.",
      ),
    ),
    Case(Providers, "{\"profiles\": {\"b\": {\"account_id\": \"zz\"}}}", #(
      400,
      "account_unknown",
      "Account does not belong to this provider",
    )),
    Case(
      Providers,
      "{\"profiles\": {\"n\": {\"extension\": \"nothere\", \"model\": \"q\"}}}",
      #(400, "provider_unknown", "Provider extension is not installed"),
    ),
    Case(
      Providers,
      "{\"profiles\": {\"c\": {\"extension\": \"openai\", \"endpoint\": \"http://127.0.0.1:1/v1\", \"account_id\": \"k1\"}}}",
      #(
        400,
        "credential_conflict",
        "Clear the API key before selecting accounts",
      ),
    ),
    Case(MCP, "{\"definitions\": null}", unpublished),
    Case(
      MCP,
      "{\"definitions\": {\"invalid\": {\"transport\": \"stdio\", \"command\": \"x\"}}, \"validate_connection\": false}",
      invalid,
    ),
    Case(
      MCP,
      "{\"definitions\": {\"n\": {\"transport\": \"stdio\", \"command\": \"x\", \"secrets\": {\"bearer_token\": \"t\"}}}, \"validate_connection\": false}",
      invalid,
    ),
    Case(
      MCP,
      "{\"definitions\": {\"local\": {\"environment\": {\"S\": {\"source\": \"literal\", \"value\": \"v\"}}, \"secrets\": {\"environment\": {\"S\": \"s\"}}}}, \"validate_connection\": false}",
      invalid,
    ),
    Case(
      MCP,
      "{\"definitions\": {\"mutate\": {\"transport\": \"http\", \"url\": \"https://x.test\"}}}",
      #(
        412,
        "precondition_failed",
        "MCP candidate inputs changed during validation",
      ),
    ),
  ]
  |> list.each(fn(case_) {
    use home <- with_home
    let assert Ok(etag) = etag(home, case_.group)
    #(case_.group, case_.patch, patch(home, case_.group, etag, case_.patch))
    |> should_equal(#(case_.group, case_.patch, Error(case_.refusal)))
  })
}

/// A crashing extension refuses publication during validation or the unlocked probe.
pub fn crashing_mcp_callbacks_leave_the_group_unchanged_test() -> Nil {
  use home <- with_home
  let owner = servers(home)
  let assert Ok(tag) = etag(home, MCP)
  let body =
    "{\"definitions\": {\"new\": {\"transport\": \"stdio\", \"command\": \"x\"}}}"
  use broken <- list.each([
    extension.McpServers(..owner, validate: fn(_, _, _) {
      panic as "invalid extension state"
    }),
    extension.McpServers(..owner, check: fn(_, _, _) {
      panic as "extension check failed"
    }),
  ])
  assert patch_with(home, MCP, tag, body, Some(broken))
    == Error(#(503, "settings_unavailable", "MCP settings are unavailable"))
  assert etag(home, MCP) == Ok(tag)
}

/// A server named for each failure kind its check can report, with the code
/// the settings API answers it with.
const kinds = [
  #("unstartable", mcp_check.Unstartable, "mcp_server_unstartable"),
  #("unreachable", mcp_check.Unreachable, "mcp_server_unreachable"),
  #("timeout", mcp_check.TimedOut, "mcp_server_timeout"),
  #("refused", mcp_check.Refused, "mcp_server_refused"),
  #("malformed", mcp_check.Malformed, "mcp_server_malformed"),
  #("incompatible", mcp_check.Incompatible, "mcp_server_incompatible"),
]

/// A server that fails its connection check is refused with 422 and the
/// code for its kind, names the server and why, and leaves the group as it
/// was: a server the user configured that does not connect is not albedo
/// being unavailable.
pub fn a_server_that_fails_its_check_is_refused_for_its_kind_test() -> Nil {
  use #(name, _, code) <- list.each(kinds)
  use home <- with_home
  let assert Ok(etag) = etag(home, MCP)
  let before = observe(home, MCP)
  patch(
    home,
    MCP,
    etag,
    "{\"definitions\": {\""
      <> name
      <> "\": {\"transport\": \"stdio\", \"command\": \"x\"}}}",
  )
  |> should_equal(
    Error(#(
      422,
      code,
      "MCP server '"
        <> name
        <> "' failed its connection check, so nothing was saved: why",
    )),
  )
  observe(home, MCP)
  |> should_equal(before)
}

/// A home that never chose reads `capped`; a saved choice reads back, and the
/// default sessions follow is what the patch saved.
pub fn live_output_reads_capped_until_chosen_test() -> Nil {
  use home <- with_home
  let mode = fn() {
    let assert Ok(settings.GroupSnapshot(value, _)) =
      settings.observe_group(home, Some(UI), [], None, fn(_) { True })
    let assert Ok(mode) =
      decode.run(value, decode.at(["live_output"], decode.string))
    mode
  }
  mode() |> should.equal("capped")
  let assert Ok(etag) = etag(home, UI)
  let assert Ok(_) = patch(home, UI, etag, "{\"live_output\": \"off\"}")
  mode() |> should.equal("off")
  live_output.default(home) |> should.equal(live_output.Off)
}

pub fn socket_servers_round_trip_and_switch_transports_test() -> Nil {
  use home <- with_home
  let assert Ok(etag) = etag(home, MCP)
  let created =
    patch(
      home,
      MCP,
      etag,
      "{\"definitions\": {\"sock\": {\"transport\": \"socket\", \"socket\": \"/tmp/mcp.sock\", \"channel\": true}}, \"validate_connection\": false}",
    )
  created |> should.be_ok
  let assert Ok(settings.GroupSnapshot(value, Some(next_etag))) =
    observe(home, MCP)
  decode.run(
    value,
    decode.at(["definitions", "sock", "transport"], decode.string),
  )
  |> should.equal(Ok("socket"))
  decode.run(value, decode.at(["definitions", "sock", "socket"], decode.string))
  |> should.equal(Ok("/tmp/mcp.sock"))
  decode.run(value, decode.at(["definitions", "sock", "channel"], decode.bool))
  |> should.equal(Ok(True))

  patch(
    home,
    MCP,
    next_etag,
    "{\"definitions\": {\"sock\": {\"enabled\": false}}, \"validate_connection\": false}",
  )
  |> should.be_ok
  let assert Ok(settings.GroupSnapshot(value, Some(next_etag))) =
    observe(home, MCP)
  decode.run(value, decode.at(["definitions", "sock", "enabled"], decode.bool))
  |> should.equal(Ok(False))

  let assert Ok(_) =
    patch(
      home,
      MCP,
      next_etag,
      "{\"definitions\": {\"sock\": {\"transport\": \"http\", \"socket\": null, \"url\": \"https://example.test/mcp\"}}, \"validate_connection\": false}",
    )
  let assert Ok(settings.GroupSnapshot(_, Some(next_etag))) = observe(home, MCP)
  let assert Ok(_) =
    patch(
      home,
      MCP,
      next_etag,
      "{\"definitions\": {\"sock\": {\"transport\": \"stdio\", \"socket\": null, \"url\": null, \"command\": \"echo\", \"arguments\": [\"hi\"]}}, \"validate_connection\": false}",
    )
  // Back to a socket, as a form does: it clears the command and sends the
  // empty argument list it has.
  let assert Ok(settings.GroupSnapshot(_, Some(next_etag))) = observe(home, MCP)
  let assert Ok(_) =
    patch(
      home,
      MCP,
      next_etag,
      "{\"definitions\": {\"sock\": {\"transport\": \"socket\", \"socket\": \"/tmp/mcp.sock\", \"command\": null, \"arguments\": []}}, \"validate_connection\": false}",
    )
  Nil
}

pub fn protocol_pins_are_refused_for_non_oauth_transports_test() -> Nil {
  use home <- with_home
  let assert Ok(etag) = etag(home, MCP)
  patch(
    home,
    MCP,
    etag,
    "{\"definitions\": {\"local\": {\"protocol_version\": \"2025-03-26\"}}, \"validate_connection\": false}",
  )
  |> should_equal(Error(invalid))
  patch(
    home,
    MCP,
    etag,
    "{\"definitions\": {\"web\": {\"oauth\": false, \"protocol_version\": \"2025-03-26\"}}, \"validate_connection\": false}",
  )
  |> should_equal(Error(invalid))
}

pub fn missing_mcp_owner_leaves_malformed_server_settings_opaque_test() -> Nil {
  use home <- with_home
  let assert Ok(before) = composition.composition_revision(home, None)
  let assert Ok(settings.GroupSnapshot(_, Some(tag))) =
    settings.observe_group(home, Some(Capabilities), [], None, fn(_) { True })
  let broken =
    string.replace(extensions, "\"type\": \"http\"", "\"enabled\": \"oops\"")
  write(home, "extensions.json", broken)
  let assert Error(_) =
    composition.composition_revision(home, Some(servers(home)))
  composition.composition_revision(home, None) |> should.equal(Ok(before))
  let assert Ok(_) = patch_with(home, Capabilities, tag, "{}", None)
  let assert Ok(_) =
    settings.observe_group(home, Some(Extensions), [], None, fn(_) { True })
  let assert Error(_) =
    composition.composition_revision(home, Some(servers(home)))
  Nil
}

/// A server saved without a ceiling reads as null and keeps none through an
/// unrelated edit, so its saved definition and catalogue fingerprint stay as
/// they were. A set ceiling is saved, and null removes it again.
pub fn a_server_without_a_ceiling_keeps_none_through_an_edit_test() -> Nil {
  use home <- with_home
  // As a daemon before the setting saved it: a saved edit always writes
  // `env` and `headers`.
  write(
    home,
    "extensions.json",
    "{\"mcp\": {\"servers\": {\"local\": {\"type\": \"stdio\", \"command\": \"echo\", \"env\": {}, \"headers\": {}}}}}",
  )
  let assert Ok(settings.GroupSnapshot(value, _)) = observe(home, MCP)
  decode.run(
    value,
    decode.at(
      ["definitions", "local", "max_call_timeout_ms"],
      decode.optional(decode.int),
    ),
  )
  |> should.equal(Ok(None))
  let before = saved_local(home)
  edit_local(home, "{\"channel\": true}")
  let edited = saved_local(home)
  decode.run(edited, decode.at(["maxCallTimeoutMs"], decode.dynamic))
  |> should.be_error
  fingerprint(edited) |> should.equal(fingerprint(before))
  edit_local(home, "{\"max_call_timeout_ms\": 600000}")
  decode.run(saved_local(home), decode.at(["maxCallTimeoutMs"], decode.int))
  |> should.equal(Ok(600_000))
  edit_local(home, "{\"max_call_timeout_ms\": null}")
  fingerprint(saved_local(home)) |> should.equal(fingerprint(before))
}

/// Patches the saved "local" server with `fields`.
fn edit_local(home: String, fields: String) -> Nil {
  let assert Ok(current) = etag(home, MCP)
  let assert Ok(_) =
    patch(
      home,
      MCP,
      current,
      "{\"definitions\": {\"local\": "
        <> fields
        <> "}, \"validate_connection\": false}",
    )
  Nil
}

/// The "local" server as `extensions.json` saves it.
fn saved_local(home: String) -> Dynamic {
  let assert Ok(bytes) = read_file(home <> "/extensions.json")
  let assert Ok(text) = bit_array.to_string(bytes)
  let assert Ok(server) =
    json.parse(text, decode.at(["mcp", "servers", "local"], decode.dynamic))
  server
}

fn fingerprint(server: Dynamic) -> String {
  let assert Ok(fingerprint) =
    servers.fingerprint(server, dynamic.properties([]))
  fingerprint
}

/// A pinned protocol version is saved as given and shown, an edit that
/// leaves it alone keeps it, and null removes the key rather than saving a
/// null.
pub fn a_pinned_protocol_version_is_saved_shown_and_removed_test() -> Nil {
  use home <- with_home
  let shown = fn() {
    let assert Ok(settings.GroupSnapshot(value, _)) = observe(home, MCP)
    decode.run(
      value,
      decode.at(
        ["definitions", "web", "protocol_version"],
        decode.optional(decode.string),
      ),
    )
  }
  let saved = fn() {
    let assert Ok(bytes) = albedo_file.read(home <> "/extensions.json")
    let assert Ok(web) =
      json.parse_bits(
        bytes,
        decode.at(
          ["mcp", "servers", "web"],
          decode.dict(decode.string, decode.dynamic),
        ),
      )
    dict.has_key(web, "protocolVersion")
  }
  assert shown() == Ok(None)
  edit_web(home, "{\"protocol_version\": \"2025-03-26\"}")
  assert shown() == Ok(Some("2025-03-26"))
  edit_web(home, "{\"channel\": true}")
  assert shown() == Ok(Some("2025-03-26"))
  edit_web(home, "{\"protocol_version\": null}")
  assert shown() == Ok(None)
  assert !saved()
}

/// A configured client saved before clients named an issuer keeps its exact
/// shape through edits that leave it alone, so no issuer appears, and an
/// edit the fingerprint ignores leaves the server's fingerprint as it was. A
/// client saved with an issuer keeps it and the view names it; one saved
/// without gets no issuer key at all.
pub fn a_configured_client_keeps_its_shape_through_other_edits_test() -> Nil {
  use home <- with_home
  write(
    home,
    "creds.json",
    string.replace(
      creds,
      "{\"bearerToken\": \"secret\"}",
      "{\"oauthClient\": {\"clientId\": \"cid\", \"clientSecret\": \"s\"}}",
    ),
  )
  let written = web_secrets(home)
  edit_web(home, "{\"channel\": false}")
  let before = web_secrets(home)
  let fingerprint = servers.fingerprint(web_config(home), before)
  edit_web(home, "{\"channel\": true}")
  let after = web_secrets(home)
  assert client_keys(after) == ["clientId", "clientSecret"]
  assert client(after) == client(written)
  assert servers.fingerprint(web_config(home), after) == fingerprint

  let issuer = "https://auth.example"
  set_client(home, "{\"client_id\": \"cid\", \"issuer\": \"" <> issuer <> "\"}")
  assert client_field(web_secrets(home), "issuer") == Ok(issuer)
  let assert Ok(settings.GroupSnapshot(value, _)) = observe(home, MCP)
  assert decode.run(
      value,
      decode.at(["definitions", "web", "auth", "client_issuer"], decode.string),
    )
    == Ok(issuer)

  set_client(home, "{\"client_id\": \"other\"}")
  assert client_field(web_secrets(home), "clientId") == Ok("other")
  assert client_keys(web_secrets(home)) == ["clientId", "clientSecret"]
}

fn client_keys(secrets: Dynamic) -> List(String) {
  let assert Ok(fields) =
    decode.run(
      secrets,
      decode.at(["oauthClient"], decode.dict(decode.string, decode.dynamic)),
    )
  dict.keys(fields) |> list.sort(string.compare)
}

fn edit_web(home: String, fields: String) -> Nil {
  let assert Ok(etag) = etag(home, MCP)
  let assert Ok(_) =
    patch(
      home,
      MCP,
      etag,
      "{\"definitions\": {\"web\": "
        <> fields
        <> "}, \"validate_connection\": false}",
    )
  Nil
}

fn client(secrets: Dynamic) -> Result(Dynamic, Nil) {
  decode.run(secrets, decode.at(["oauthClient"], decode.dynamic))
  |> result.replace_error(Nil)
}

fn set_client(home: String, client: String) -> Nil {
  edit_web(home, "{\"secrets\": {\"oauth_client\": " <> client <> "}}")
}

fn web_secrets(home: String) -> Dynamic {
  saved(home, "creds.json", ["mcp", "web"])
}

fn web_config(home: String) -> Dynamic {
  saved(home, "extensions.json", ["mcp", "servers", "web"])
}

fn saved(home: String, file: String, path: List(String)) -> Dynamic {
  let assert Ok(bytes) = albedo_file.read(home <> "/" <> file)
  let assert Ok(value) = json.parse_bits(bytes, decode.at(path, decode.dynamic))
  value
}

fn client_field(secrets: Dynamic, key: String) -> Result(String, Nil) {
  decode.run(secrets, decode.at(["oauthClient", key], decode.string))
  |> result.replace_error(Nil)
}

pub fn preconditions_and_store_failures_answer_their_refusal_test() -> Nil {
  use home <- with_home
  patch(home, UI, "", "{\"tools\": true}")
  |> should_equal(
    Error(#(
      428,
      "precondition_required",
      "If-Match is required. Read this settings group and send its current ETag with the change.",
    )),
  )
  patch(home, UI, "\"stale\"", "{\"tools\": true}")
  |> should_equal(
    Error(#(
      412,
      "precondition_failed",
      "These settings changed since you loaded them. Reload this settings group before applying your edits again.",
    )),
  )
  let assert Ok(settings.GroupSnapshot(_, Some(etag))) =
    settings.observe_group(home, Some(MCP), [], None, fn(_) { True })
  patch_with(
    home,
    MCP,
    etag,
    "{\"definitions\": {\"n\": {\"transport\": \"stdio\", \"command\": \"x\"}}}",
    None,
  )
  |> should_equal(
    Error(#(503, "mcp_unavailable", "no installed extension checks MCP servers")),
  )
  write(home, ".settings-recovery", "junk")
  patch(home, UI, etag, "{}")
  |> should_equal(
    Error(#(
      503,
      "settings_unavailable",
      "Albedo cannot safely read the settings recovery record.",
    )),
  )
}

/// A profile saved under an extension that is no longer installed stays as
/// it is and does not block edits to the others. It cannot be changed or
/// made anew, and it can be deleted.
pub fn a_profile_of_a_removed_extension_blocks_no_other_edit_test() -> Nil {
  use home <- with_home
  let gone =
    "{\"extension\": \"gone\", \"model\": \"old\", \"protocol\": \"chat_completions\", \"accountId\": \"x9\"}"
  write(
    home,
    "config.json",
    string.replace(config, "\"b\": {", "\"old\": " <> gone <> ", \"b\": {"),
  )
  let unknown = #(
    400,
    "provider_unknown",
    "Provider extension is not installed",
  )
  let edit = fn(patch_text) {
    let assert Ok(tag) = etag(home, Providers)
    patch(home, Providers, tag, patch_text)
  }
  edit("{\"profiles\": {\"b\": {\"model\": \"g\"}}}") |> should_equal(Ok(""))
  saved(home, "config.json", ["providers", "b", "model"])
  |> should_equal(dynamic.string("g"))
  saved(home, "config.json", ["providers", "old"]) |> should_equal(parsed(gone))
  edit("{\"profiles\": {\"old\": {\"model\": \"new\"}}}")
  |> should_equal(Error(unknown))
  edit("{\"profiles\": {\"n\": {\"extension\": \"gone\", \"model\": \"q\"}}}")
  |> should_equal(Error(unknown))
  edit("{\"renames\": {\"old\": \"older\"}}") |> should_equal(Error(unknown))
  saved(home, "config.json", ["providers", "old"]) |> should_equal(parsed(gone))
  edit("{\"profiles\": {\"old\": null}}") |> should_equal(Ok(""))
  let assert Ok(left) =
    decode.run(
      saved(home, "config.json", ["providers"]),
      decode.dict(decode.string, decode.dynamic),
    )
  dict.keys(left) |> list.sort(string.compare) |> should_equal(["a", "b", "c"])
}

/// A profile whose saved account is gone keeps that choice through edits to
/// it and to the others. A changed choice is still checked, and choosing an
/// account that exists or none works.
pub fn a_profile_of_a_missing_account_blocks_no_other_edit_test() -> Nil {
  use home <- with_home
  let gone =
    "{\"extension\": \"openai\", \"model\": \"old\", \"baseUrl\": \"http://127.0.0.1:1/v1\", \"protocol\": \"chat_completions\", "
  write(
    home,
    "config.json",
    string.replace(
      config,
      "\"b\": {",
      "\"pinned\": "
        <> gone
        <> "\"accountId\": \"x9\"}, \"listed\": "
        <> gone
        <> "\"accountIds\": [\"k1\", \"x9\"]}, \"b\": {",
    ),
  )
  let unknown = #(
    400,
    "account_unknown",
    "Account does not belong to this provider",
  )
  let edit = fn(patch_text) {
    let assert Ok(tag) = etag(home, Providers)
    patch(home, Providers, tag, patch_text)
  }
  let field = fn(name, key) {
    saved(home, "config.json", ["providers", name, key])
  }
  edit("{\"profiles\": {\"b\": {\"model\": \"g\"}}}") |> should_equal(Ok(""))
  field("b", "model") |> should_equal(dynamic.string("g"))
  edit(
    "{\"default_profile\": \"pinned\", \"profiles\": {\"pinned\": {\"model\": \"new\"}}}",
  )
  |> should_equal(Ok(""))
  field("pinned", "model") |> should_equal(dynamic.string("new"))
  field("pinned", "accountId") |> should_equal(dynamic.string("x9"))
  edit("{\"profiles\": {\"listed\": {\"model\": \"new\"}}}")
  |> should_equal(Ok(""))
  field("listed", "accountIds") |> should_equal(parsed("[\"k1\", \"x9\"]"))

  [
    "{\"profiles\": {\"pinned\": {\"account_id\": \"x8\"}}}",
    "{\"profiles\": {\"pinned\": {\"extension\": \"codex\"}}}",
    "{\"profiles\": {\"pinned\": {\"endpoint\": \"http://127.0.0.1:2/v1\"}}}",
    "{\"profiles\": {\"listed\": {\"account_ids\": [\"x9\"]}}}",
    "{\"profiles\": {\"n\": {\"extension\": \"openai\", \"model\": \"q\", \"endpoint\": \"http://127.0.0.1:1/v1\", \"protocol\": \"chat_completions\", \"account_id\": \"x9\"}}}",
  ]
  |> list.each(fn(patch_text) {
    #(patch_text, edit(patch_text))
    |> should_equal(#(patch_text, Error(unknown)))
  })
  edit("{\"profiles\": {\"pinned\": {\"account_id\": \"k1\"}}}")
  |> should_equal(Ok(""))
  field("pinned", "accountId") |> should_equal(dynamic.string("k1"))
  edit("{\"profiles\": {\"listed\": {\"account_ids\": null}}}")
  |> should_equal(Ok(""))
}

/// A hand edit outside the current bounds must not block a change to a
/// different key or be silently rewritten by that change.
pub fn invalid_saved_overrides_do_not_block_other_settings_test() -> Nil {
  use home <- with_home
  write(
    home,
    "extensions.json",
    "{\"compactAt\":{\"old\":0,\"current\":8192},\"raisedCaps\":{\"old\":\"true\"}}",
  )
  let assert Ok(tag) = etag(home, Models)
  let assert Ok(_) =
    patch(home, Models, tag, "{\"raised_caps\":{\"current\":true}}")
  let assert Ok(settings.GroupSnapshot(models, _)) =
    settings.observe_group(home, Some(Models), [], None, fn(_) { True })
  assert models
    == parsed(
      "{\"compact_at\":{\"current\":8192},\"raised_caps\":{\"current\":true}}",
    )
  assert saved(home, "extensions.json", ["compactAt", "old"]) == dynamic.int(0)
  assert saved(home, "extensions.json", ["raisedCaps", "old"])
    == dynamic.string("true")

  write(
    home,
    "config.json",
    string.replace(
      config,
      "\"b\": {",
      "\"b\": {\"imageEdge\":0, \"effort\":false, ",
    ),
  )
  let assert Ok(tag) = etag(home, Providers)
  let assert Ok(_) =
    patch(home, Providers, tag, "{\"profiles\":{\"a\":{\"model\":\"g\"}}}")
  let assert Ok(settings.GroupSnapshot(providers, _)) =
    settings.observe_group(home, Some(Providers), [], None, fn(_) { True })
  list.each(["image_edge", "effort"], fn(field) {
    assert decode.run(
        providers,
        decode.at(["profiles", "b", field], decode.dynamic),
      )
      == Ok(parsed("null"))
  })
  assert saved(home, "config.json", ["providers", "b", "imageEdge"])
    == dynamic.int(0)
}

/// A patch of a profile's other fields keeps the agent it holds.
pub fn a_profile_patch_keeps_its_agent_test() -> Nil {
  use home <- with_home
  let agent =
    "{\"command\": [\"agy\", \"acp\"], \"env\": {\"KEY\": {\"env\": \"AGY_KEY\"}}, \"fallback\": \"a\"}"
  write(
    home,
    "config.json",
    string.replace(config, "\"b\": {", "\"b\": {\"agent\": " <> agent <> ", "),
  )
  let assert Ok(tag) = etag(home, Providers)
  patch(home, Providers, tag, "{\"profiles\": {\"b\": {\"model\": \"g\"}}}")
  |> should_equal(Ok(""))
  saved(home, "config.json", ["providers", "b", "model"])
  |> should_equal(dynamic.string("g"))
  saved(home, "config.json", ["providers", "b", "agent"])
  |> should_equal(parsed(agent))
}

/// A patch's `agent` merges into the saved one and reads back as it stands.
/// Its environment is saved as `config.json` spells it, a null member or
/// variable is removed, and a null `agent` removes it.
pub fn a_profile_patch_writes_and_removes_an_agent_test() -> Nil {
  use home <- with_home
  let written = fn(models) { "{\"command\": [\"agy\", \"acp\"],
      \"environment\": {\"KEY\": {\"source\": \"env\", \"value\": \"AGY_KEY\"},
        \"TERM\": {\"source\": \"literal\", \"value\": \"dumb\"}},
      \"mode\": \"plan\", \"flavor\": \"antigravity\",
      \"models\": " <> models <> ", \"fallback\": \"a\"}" }
  set_agent(home, "b", written("[\"m1\", \"m2\", \"m1\"]"))
  |> should_equal(Ok(""))
  saved(home, "config.json", ["providers", "b", "agent"])
  |> should_equal(parsed(
    "{\"command\": [\"agy\", \"acp\"],
      \"env\": {\"KEY\": {\"env\": \"AGY_KEY\"}, \"TERM\": \"dumb\"},
      \"mode\": \"plan\", \"flavor\": \"antigravity\",
      \"models\": [\"m1\", \"m2\"], \"fallback\": \"a\"}",
  ))
  projected_agent(home, "b")
  |> should_equal(parsed(written("[\"m1\", \"m2\"]")))

  // Members the patch leaves out stay, a null one goes, and the environment
  // merges by variable.
  set_agent(
    home,
    "b",
    "{\"mode\": null, \"models\": [\"m3\"],
      \"environment\": {\"KEY\": null,
        \"LANG\": {\"source\": \"literal\", \"value\": \"C\"}}}",
  )
  |> should_equal(Ok(""))
  saved(home, "config.json", ["providers", "b", "agent"])
  |> should_equal(parsed(
    "{\"command\": [\"agy\", \"acp\"],
      \"env\": {\"LANG\": \"C\", \"TERM\": \"dumb\"},
      \"flavor\": \"antigravity\", \"models\": [\"m3\"], \"fallback\": \"a\"}",
  ))

  set_agent(
    home,
    "b",
    "{\"environment\": null, \"flavor\": null, \"models\": null,
      \"fallback\": null}",
  )
  |> should_equal(Ok(""))
  saved(home, "config.json", ["providers", "b", "agent"])
  |> should_equal(parsed("{\"command\": [\"agy\", \"acp\"]}"))
  projected_agent(home, "b")
  |> should_equal(parsed(
    "{\"command\": [\"agy\", \"acp\"], \"environment\": {}, \"mode\": null,
      \"flavor\": null, \"models\": [], \"fallback\": null}",
  ))

  // Each agent the daemon starts in a way of its own is saved by its name.
  list.each(["antigravity", "omp"], fn(flavor) {
    set_agent(home, "b", "{\"flavor\": \"" <> flavor <> "\"}")
    |> should_equal(Ok(""))
    saved(home, "config.json", ["providers", "b", "agent", "flavor"])
    |> should_equal(dynamic.string(flavor))
    projected_agent(home, "b")
    |> decode.run(decode.at(["flavor"], decode.string))
    |> should_equal(Ok(flavor))
  })

  set_agent(home, "b", "null") |> should_equal(Ok(""))
  saved(home, "config.json", ["providers", "b"])
  |> decode.run(decode.dict(decode.string, decode.dynamic))
  |> result.map(dict.has_key(_, "agent"))
  |> should_equal(Ok(False))
  projected_agent(home, "b") |> should_equal(parsed("null"))
  projected_agent(home, "a") |> should_equal(parsed("null"))
}

/// An `agent` the profile's owner would not read is refused, and so is a
/// fallback that names no profile. A refused patch saves nothing.
pub fn a_profile_patch_refuses_an_agent_it_cannot_save_test() -> Nil {
  use home <- with_home
  let unknown = #(409, "unknown_profile", "no profile is named nope")
  [
    #("\"agy acp\"", invalid),
    #("{}", invalid),
    #("{\"mode\": \"plan\"}", invalid),
    #("{\"command\": null}", invalid),
    #("{\"command\": []}", invalid),
    #("{\"command\": [\" \"]}", invalid),
    #("{\"command\": [\"agy\"], \"args\": [\"acp\"]}", invalid),
    #("{\"command\": [\"agy\"], \"environment\": []}", invalid),
    #("{\"command\": [\"agy\"], \"environment\": {\"K\": \"v\"}}", invalid),
    #(
      "{\"command\": [\"agy\"], \"environment\": {\"K\": {\"source\": \"literal\", \"value\": \"v\", \"secret\": true}}}",
      invalid,
    ),
    #(
      "{\"command\": [\"agy\"], \"environment\": {\"K\": {\"source\": \"file\", \"value\": \"v\"}}}",
      invalid,
    ),
    #(
      "{\"command\": [\"agy\"], \"environment\": {\"1K\": {\"source\": \"literal\", \"value\": \"v\"}}}",
      invalid,
    ),
    #(
      "{\"command\": [\"agy\"], \"environment\": {\"K\": {\"source\": \"env\", \"value\": \"not a name\"}}}",
      invalid,
    ),
    #("{\"command\": [\"agy\"], \"mode\": \"\"}", invalid),
    #("{\"command\": [\"agy\"], \"flavor\": \"codex\"}", invalid),
    #("{\"command\": [\"agy\"], \"models\": [\"\"]}", invalid),
    #("{\"command\": [\"agy\"], \"fallback\": \"b\"}", invalid),
    #("{\"command\": [\"agy\"], \"fallback\": \"nope\"}", unknown),
  ]
  |> list.each(fn(refused) {
    case set_agent(home, "b", refused.0) == Error(refused.1) {
      True -> Nil
      False -> panic as { refused.0 <> " was not refused as expected" }
    }
  })
  saved(home, "config.json", ["providers"])
  |> should_equal(saved_fixture(["providers"]))
}

/// A fallback may name a profile the same patch creates, and follows that
/// profile when it is renamed.
pub fn an_agent_fallback_follows_its_profile_test() -> Nil {
  use home <- with_home
  let assert Ok(tag) = etag(home, Providers)
  patch(
    home,
    Providers,
    tag,
    "{\"profiles\": {
      \"n\": {\"extension\": \"openai\", \"model\": \"m\",
        \"endpoint\": \"http://127.0.0.1:1/v1\"},
      \"b\": {\"agent\": {\"command\": [\"agy\"], \"fallback\": \"n\"}}}}",
  )
  |> should_equal(Ok(""))
  let assert Ok(tag) = etag(home, Providers)
  patch(home, Providers, tag, "{\"renames\": {\"n\": \"later\"}}")
  |> should_equal(Ok(""))
  saved(home, "config.json", ["providers", "b", "agent", "fallback"])
  |> should_equal(dynamic.string("later"))
}

fn set_agent(
  home: String,
  profile: String,
  agent: String,
) -> Result(String, settings.Refusal) {
  use tag <- result.try(etag(home, Providers))
  patch(
    home,
    Providers,
    tag,
    "{\"profiles\": {\"" <> profile <> "\": {\"agent\": " <> agent <> "}}}",
  )
}

/// A profile's `agent` as the providers group shows it.
fn projected_agent(home: String, profile: String) -> Dynamic {
  let assert Ok(settings.GroupSnapshot(value, _)) = observe(home, Providers)
  let assert Ok(agent) =
    decode.run(value, decode.at(["profiles", profile, "agent"], decode.dynamic))
  agent
}

fn parsed(text: String) -> Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

/// What the fixture `config.json` holds at `path`.
fn saved_fixture(path: List(String)) -> Dynamic {
  let assert Ok(value) = json.parse(config, decode.at(path, decode.dynamic))
  value
}

fn observe(
  home: String,
  group: settings.Group,
) -> Result(settings.GroupSnapshot, settings.Refusal) {
  settings.observe_group(home, Some(group), [], Some(servers(home)), fn(_) {
    True
  })
}

fn etag(
  home: String,
  group: settings.Group,
) -> Result(String, settings.Refusal) {
  case observe(home, group) {
    Ok(settings.GroupSnapshot(_, Some(etag))) -> Ok(etag)
    Ok(_) -> Error(#(0, "", "no etag"))
    Error(refusal) -> Error(refusal)
  }
}

fn patch(
  home: String,
  group: settings.Group,
  etag: String,
  patch: String,
) -> Result(String, settings.Refusal) {
  patch_with(home, group, etag, patch, Some(servers(home)))
}

fn patch_with(
  home: String,
  group: settings.Group,
  etag: String,
  patch: String,
  mcp: Option(extension.McpServers),
) -> Result(String, settings.Refusal) {
  settings.patch_group(
    home,
    group,
    etag,
    parsed(patch),
    ["openai", "bedrock", "codex", "scorer"],
    [],
    resolve,
    defaults,
    fn(_, publish) { publish() },
    [],
    mcp,
    key_environment.empty(),
    fn(extension) { extension != "scorer" },
  )
  |> keep_refusal
}

/// A refusal, or `Ok("")` for any success, so cases compare refusals only.
fn keep_refusal(
  answer: Result(a, settings.Refusal),
) -> Result(String, settings.Refusal) {
  case answer {
    Ok(_) -> Ok("")
    Error(refusal) -> Error(refusal)
  }
}

/// MCP checks that refuse `invalid`, fail a server named for a failure kind
/// (`kinds`), and change the saved secrets of `mutate` while it is probed
/// outside the lock.
fn servers(home: String) -> extension.McpServers {
  let assert Some(owner) =
    extension.mcp_servers([albedo_ext_mcp.configured_extension()])
  extension.McpServers(
    ..owner,
    names: fn() { Ok([]) },
    validate: fn(name, _, _) {
      case name {
        "invalid" -> Error("bad server")
        _ -> Ok(Nil)
      }
    },
    check: fn(name, _, _) {
      let kind =
        list.find(kinds, fn(failing) { failing.0 == name })
        |> result.map(fn(failing) { failing.1 })
      case kind, name {
        Ok(kind), _ -> Error(mcp_check.Failure(kind, "why"))
        Error(Nil), "mutate" -> {
          write(
            home,
            "creds.json",
            string.replace(
              creds,
              "\"mcp\": {",
              "\"mcp\": {\"mutate\": {\"headers\": {\"X\": \"v\"}}, ",
            ),
          )
          Ok(Nil)
        }
        Error(Nil), _ -> Ok(Nil)
      }
    },
  )
}

fn resolve(
  patch: Dynamic,
) -> Result(dict.Dict(String, dict.Dict(String, Option(Bool))), String) {
  case decode.run(patch, decode.at(["choices"], decode.string)) {
    Ok("changed") -> Error("catalog changed")
    Ok("long") ->
      Ok(
        dict.from_list([
          #("skills", dict.from_list([#(string.repeat("n", 513), Some(True))])),
        ]),
      )
    Ok("big") ->
      Ok(
        dict.from_list([
          #(
            "skills",
            int.range(1, 120_001, dict.new(), fn(choices, n) {
              dict.insert(choices, int.to_string(n), Some(True))
            }),
          ),
        ]),
      )
    _ -> Ok(dict.new())
  }
}

fn defaults(
  current: List(#(String, Bool)),
  changes: List(#(String, Option(Bool))),
) -> Result(List(#(String, Bool)), settings.Refusal) {
  case list.key_find(changes, "conflict") {
    Ok(_) -> Error(#(400, "selection_conflict", "choose one"))
    Error(Nil) -> Ok(current)
  }
}

fn should_equal(actual: a, expected: a) -> Nil {
  case actual == expected {
    True -> Nil
    False -> panic as string.inspect(#(actual, expected))
  }
}

/// Runs `run` in a fresh home holding the fixture documents, removed after.
fn with_home(run: fn(String) -> Nil) -> Nil {
  let root = albedo_env.lookup("TMPDIR") |> option.unwrap("/tmp")
  let home =
    root <> "/albedo-settings-" <> int.to_string(unique_integer([Positive]))
  let assert True = make_dir(home) == ok()
  write(home, "config.json", config)
  write(home, "creds.json", creds)
  write(home, "extensions.json", extensions)
  write(
    home,
    "capabilities.json",
    "{\"global\": {\"skills\": {\"foo\": true}}}",
  )
  write(home, "picker.json", json.to_string(json.object([])))
  run(home)
  let assert True = del_dir_r(home) == ok()
  Nil
}

fn write(home: String, file: String, text: String) -> Nil {
  let assert True = write_file(home <> "/" <> file, <<text:utf8>>) == ok()
  Nil
}

type UniqueOption {
  Positive
}

/// `ok`, which these file calls answer on success.
fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(UniqueOption)) -> Int

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic
