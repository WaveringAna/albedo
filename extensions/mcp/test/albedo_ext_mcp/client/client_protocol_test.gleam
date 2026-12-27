//// Pure client protocol decisions: framing of MCP session identity metadata
//// (`_meta["sh.albedo/session"]`), and the failure kind an opening request's
//// end is reported as.
////
//// Defects: malformed JSON when injecting `_meta` into empty, populated, or
//// whitespace-padded params; dropping `sh.albedo/session` or existing
//// `io.modelcontextprotocol/*` metadata on modern requests or subscriptions;
//// leaking `_meta` onto sessionless legacy requests, notifications, or `ping`
//// results; losing original params or notification fields; or asking for
//// progress in a second `_meta` that hides the first, or not at all.

import albedo_ext_mcp/client/client_protocol as protocol
import albedo_ext_mcp/client/open_failure
import albedo_ext_mcp/protocol/http
import albedo_ext_mcp/protocol/jsonrpc
import albedo_property
import albedo_sdk/mcp_check
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import qcheck.{type Generator}

type Case {
  Case(
    era: Option(protocol.Era),
    session: Option(protocol.Identity),
    params_empty: Bool,
    leading_space: Bool,
    arg_value: String,
    with_events: Bool,
  )
}

fn identity_gen() -> Generator(Option(protocol.Identity)) {
  let text = qcheck.string()
  qcheck.option_from(qcheck.map2(text, text, protocol.Identity))
}

fn era_gen() -> Generator(Option(protocol.Era)) {
  qcheck.from_generators(qcheck.return(None), [
    qcheck.return(Some(protocol.Legacy("2025-11-25"))),
    qcheck.return(Some(protocol.Modern(protocol.newest_modern_version))),
  ])
}

fn case_gen() -> Generator(Case) {
  qcheck.map6(
    era_gen(),
    identity_gen(),
    qcheck.bool(),
    qcheck.bool(),
    qcheck.string(),
    qcheck.bool(),
    Case,
  )
}

fn assert_session_meta(
  meta: Dynamic,
  expected: Option(protocol.Identity),
) -> Nil {
  let found =
    decode.run(
      meta,
      decode.optional_field(
        "sh.albedo/session",
        None,
        decode.optional({
          use id <- decode.field("id", decode.string)
          use name <- decode.field("name", decode.string)
          decode.success(protocol.Identity(id:, name:))
        }),
        decode.success,
      ),
    )
  assert found == Ok(expected)
}

pub fn framed_requests_carry_session_identity_and_preserve_params_test() -> Nil {
  use item <- albedo_property.run(120, case_gen())
  let raw_params = case item.params_empty {
    True -> "{}"
    False ->
      json.object([#("value", json.string(item.arg_value))]) |> json.to_string
  }
  let raw_params = case item.leading_space {
    True -> "  " <> raw_params
    False -> raw_params
  }
  let extensions = case item.with_events {
    True -> [protocol.events_extension]
    False -> []
  }
  let #(framed_params, _) =
    protocol.framed(
      item.era,
      "tools/call",
      raw_params,
      [],
      extensions,
      item.session,
      None,
    )
  let assert Ok(decoded) = json.parse(framed_params, decode.dynamic)
  case item.params_empty {
    True -> Nil
    False -> {
      assert decode.run(decoded, decode.at(["value"], decode.string))
        == Ok(item.arg_value)
    }
  }
  let meta = decode.run(decoded, decode.at(["_meta"], decode.dynamic))
  case item.era, item.session {
    Some(protocol.Modern(version)), _ -> {
      let assert Ok(meta) = meta
      assert decode.run(
          meta,
          decode.at(["io.modelcontextprotocol/protocolVersion"], decode.string),
        )
        == Ok(version)
      assert_session_meta(meta, item.session)
    }
    _, Some(_) -> {
      let assert Ok(meta) = meta
      assert_session_meta(meta, item.session)
    }
    _, None -> {
      assert result.is_error(meta)
      assert framed_params == raw_params
    }
  }
}

pub fn a_progress_token_rides_in_the_requests_one_meta_test() -> Nil {
  let generator =
    qcheck.map3(
      era_gen(),
      identity_gen(),
      qcheck.bounded_int(0, 1_000_000),
      fn(era, session, token) { #(era, session, token) },
    )
  use #(era, session, token) <- albedo_property.run(120, generator)
  let params = json.object([#("value", json.int(token))]) |> json.to_string
  let #(framed_params, _) =
    protocol.framed(era, "tools/call", params, [], [], session, Some(token))
  let assert Ok(decoded) = json.parse(framed_params, decode.dynamic)
  assert decode.run(decoded, decode.at(["value"], decode.int)) == Ok(token)
  let assert Ok(meta) =
    decode.run(decoded, decode.at(["_meta"], decode.dynamic))
  assert decode.run(meta, decode.at(["progressToken"], decode.int)) == Ok(token)
  assert_session_meta(meta, session)
}

pub fn notifications_subscriptions_and_ping_results_carry_session_identity_test() -> Nil {
  use item <- albedo_property.run(120, case_gen())
  // Notifications keep their fields and add `_meta` only when a session exists.
  let notification =
    protocol.notification_params(
      [#("reason", json.string(item.arg_value))],
      item.session,
    )
    |> json.to_string
  let assert Ok(decoded_note) = json.parse(notification, decode.dynamic)
  assert decode.run(decoded_note, decode.at(["reason"], decode.string))
    == Ok(item.arg_value)
  case item.session {
    None -> {
      assert decode.run(decoded_note, decode.at(["_meta"], decode.dynamic))
        |> result.is_error
    }
    Some(_) -> {
      let assert Ok(meta) =
        decode.run(decoded_note, decode.at(["_meta"], decode.dynamic))
      assert_session_meta(meta, item.session)
    }
  }

  // `ping` results are `{}` without a session and carry `_meta` with one.
  let ping_text = protocol.result_meta(item.session) |> json.to_string
  let assert Ok(decoded_ping) = json.parse(ping_text, decode.dynamic)
  case item.session {
    None -> {
      assert ping_text == "{}"
    }
    Some(_) -> {
      let assert Ok(meta) =
        decode.run(decoded_ping, decode.at(["_meta"], decode.dynamic))
      assert_session_meta(meta, item.session)
    }
  }

  // Modern `subscriptions/listen` frames carry session identity when present.
  let #(frame, _) =
    protocol.subscription(
      Some(protocol.Modern(protocol.newest_modern_version)),
      dynamic.properties([]),
      7,
      item.session,
    )
  let assert Ok(decoded_sub) =
    json.parse(string_tree.to_string(frame), decode.dynamic)
  let assert Ok(sub_meta) =
    decode.run(decoded_sub, decode.at(["params", "_meta"], decode.dynamic))
  assert_session_meta(sub_meta, item.session)
}

pub fn stream_reopen_starts_at_one_second_and_doubles_test() -> Nil {
  protocol.reopen("", 1, None, 9, 60_000)
  |> should_reconnect(1, 1000)
  protocol.reopen("", 2, None, 9, 60_000)
  |> should_reconnect(2, 2000)
  protocol.reopen("", 9, None, 9, 60_000)
  |> should_reconnect(9, 60_000)
}

fn should_reconnect(
  decision: protocol.ListenDecision,
  failures: Int,
  wait: Int,
) -> Nil {
  let assert protocol.Reconnect("", got_failures, got_wait) = decision
  assert got_failures == failures
  assert got_wait == wait
}

pub fn stream_authorization_refreshes_a_refused_token_test() -> Nil {
  let token_calls = process.new_subject()
  let stream_calls = process.new_subject()
  let token_fn = fn(refused) {
    process.send(token_calls, refused)
    case refused {
      None -> Ok(Some("stale"))
      Some("stale") -> Ok(Some("fresh"))
      Some(_) -> Ok(None)
    }
  }
  let challenged_fn = fn(status, value) {
    "challenge " <> int.to_string(status) <> " " <> value
  }
  let stream = fn(headers) {
    process.send(stream_calls, headers)
    case list.key_find(headers, "authorization") {
      Ok("Bearer stale") -> http.StreamChallenged(401, "Bearer")
      Ok("Bearer fresh") -> http.Closed
      _ -> http.StreamChallenged(401, "Bearer")
    }
  }
  let assert Ok(http.Closed) =
    protocol.authorized_stream(Some(#(token_fn, challenged_fn)), [], stream)
  let assert Ok(None) = process.receive(token_calls, 0)
  let assert Ok(Some("stale")) = process.receive(token_calls, 0)
  let assert Ok([#("authorization", "Bearer stale")]) =
    process.receive(stream_calls, 0)
  let assert Ok([#("authorization", "Bearer fresh")]) =
    process.receive(stream_calls, 0)
  Nil
}

/// Each way a POST ends without its response is the failure kind the user
/// is told: an error status was refused, an answer that is not MCP is
/// malformed, and a broken exchange is unreachable.
pub fn a_post_without_its_response_fails_as_its_kind_test() -> Nil {
  let kind = fn(outcome) {
    case protocol.evaluate_posted(outcome, Some(1), False) {
      protocol.PostFailed(1, _, kind) -> Ok(kind)
      _ -> Error(Nil)
    }
  }
  assert kind(http.Refused(404)) == Ok(mcp_check.Refused)
  assert kind(http.Challenged(403, "Bearer")) == Ok(mcp_check.Refused)
  assert kind(http.Finished) == Ok(mcp_check.Malformed)
  assert kind(http.Unreadable("the MCP response is not UTF-8"))
    == Ok(mcp_check.Malformed)
  assert kind(http.Failed("connection failed: econnrefused"))
    == Ok(mcp_check.Unreachable)
}

/// `initialize` refused is Refused, answered without a version is
/// Malformed, and answered with a version albedo does not speak is
/// Incompatible.
pub fn a_failed_initialize_names_its_kind_test() -> Nil {
  let refused =
    protocol.evaluate_initialize(
      Error(jsonrpc.Rejection(-32_600, "no", dynamic.nil())),
    )
  let assert Error(#(_, mcp_check.Refused)) = refused
  let assert Ok(unversioned) = json.parse("{}", decode.dynamic)
  let assert Error(#(_, mcp_check.Malformed)) =
    protocol.evaluate_initialize(Ok(unversioned))
  let assert Ok(future) =
    json.parse("{\"protocolVersion\": \"2099-01-01\"}", decode.dynamic)
  let assert Error(#(_, mcp_check.Incompatible)) =
    protocol.evaluate_initialize(Ok(future))
  Nil
}

/// Regression: the versions a server lists were cut to one line before the
/// values it was sent left them, so escape codes ahead of a sent value could
/// leave its first part in the line a user is shown.
pub fn a_listed_version_is_not_cut_before_secrets_leave_it_test() -> Nil {
  let secret = "sk-version-secret-0123456789abcdef"
  let padding = string.repeat("\u{1B}[m", 5)
  let versions =
    list.repeat(padding, 14)
    |> list.append([secret])
    |> list.map(json.string)
  let data = json.object([#("supported", json.preprocessed_array(versions))])
  let assert Ok(data) = json.parse(json.to_string(data), decode.dynamic)
  let assert protocol.Incompatible(reason) =
    protocol.evaluate_discover(
      Error(jsonrpc.Rejection(jsonrpc.unsupported_protocol_version, "", data)),
    )
  let failure = open_failure.new(mcp_check.Incompatible, reason, [secret])
  assert !string.contains(failure.reason, "sk-version")
}
