//// Which answer a waiting sign-in takes: a browser callback only with its
//// own state, and then, when its authorization server is known, only with
//// that server's `iss`, an error as much as a code, else it is a mix-up
//// that ends the sign-in at once; a pasted address or query string under
//// the same rules, `code#state` only with its state, and a code alone only
//// in a manual sign-in, neither from a server that promised `iss`; and a
//// paste it cannot take asks for another. Defects: login CSRF through a
//// pasted code, a mix-up, any page aborting a sign-in, or a mistyped paste
//// ending one. The rules are pure, so the cases are tables; the
//// flow that runs them is covered in
//// apps/albedo/test/albedo/platform/accounts/oauth_test.gleam.

import albedo_bytes/scalars
import albedo_sdk/oauth
import albedo_sdk/oauth_answer.{Again, Code, Elsewhere, Ends, Foreign}
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const state = "s1"

fn callback(pairs: List(#(String, String))) -> oauth_answer.Answer {
  oauth_answer.callback_answer(dict.from_list(pairs), state, None)
}

pub fn a_callback_is_this_sign_ins_only_with_its_state_test() -> Nil {
  assert callback([#("code", "c"), #("state", state)]) == Code("c", None)
  assert callback([#("code", "c"), #("state", state), #("iss", "https://a")])
    == Code("c", Some("https://a"))
  let assert Ends(_) =
    callback([#("error", "access_denied"), #("state", state)])
  let others = [
    [#("error", "access_denied")],
    [#("error", "access_denied"), #("state", "other")],
    [#("error", "access_denied"), #("state", "")],
    [#("code", "c")],
    [#("code", "c"), #("state", "other")],
    [#("code", ""), #("state", state)],
    [],
  ]
  assert list.filter(others, fn(pairs) { callback(pairs) != Elsewhere }) == []
}

/// When the login names its authorization server, a callback with this
/// sign-in's state must come from it (RFC 9207 section 2.4), an error as
/// much as a code: one naming another, or naming none when the server
/// promised to, is a mix-up, which ends the sign-in, and its `error` is
/// never acted on. Without the state it stays another page's.
pub fn a_callback_from_another_issuer_is_a_mix_up_test() -> Nil {
  let promised = Some(oauth.Issuer("https://as.example", True))
  let quiet = Some(oauth.Issuer("https://as.example", False))
  let answer = fn(pairs, issuer) {
    oauth_answer.callback_answer(
      dict.from_list([#("state", state), ..pairs]),
      state,
      issuer,
    )
  }
  let evil = #("iss", "https://evil.example")
  let honest = #("iss", "https://as.example")
  let refusal = #("error", "access_denied")
  let code = #("code", "c")
  assert answer([evil, refusal], promised) == Foreign
  assert answer([refusal], promised) == Foreign
  assert answer([evil, refusal], quiet) == Foreign
  assert answer([evil, code], quiet) == Foreign
  assert answer([code], promised) == Foreign
  let stateless = fn(pairs) {
    oauth_answer.callback_answer(dict.from_list(pairs), state, promised)
  }
  assert stateless([evil, code]) == Elsewhere
  assert stateless([evil, refusal]) == Elsewhere
  let assert Ends(_) = answer([honest, refusal], promised)
  let assert Ends(_) = answer([refusal], quiet)
  assert answer([honest, code], promised)
    == Code("c", Some("https://as.example"))
  assert answer([code], quiet) == Code("c", None)
}

/// A server's error text reaches the log bounded.
pub fn an_error_callbacks_text_is_bounded_test() -> Nil {
  let long = string.repeat("é", 10_000)
  let assert Ends(reason) =
    callback([#("error", "x"), #("state", state), #("error_description", long)])
  assert scalars.length(reason) <= 300
}

pub fn a_pasted_answer_needs_its_state_unless_a_code_alone_may_do_test() -> Nil {
  let taken = [
    "http://127.0.0.1:9/cb?code=c&state=s1",
    "  http://127.0.0.1:9/cb?state=s1&code=c ",
    "http://127.0.0.1:9/cb?code=c&state=s1#done",
    "c#s1",
    "?code=c&state=s1",
    "?code=c&state=s1#done",
    "code=c&state=s1",
  ]
  use bare <- list.each([False, True])
  let pasted = fn(text) { oauth_answer.pasted_answer(text, state, None, bare) }
  assert list.filter(taken, fn(text) { pasted(text) != Code("c", None) }) == []
  // A paste the sign-in cannot take asks for another, it does not end it.
  let again = [
    "http://127.0.0.1:9/cb?code=c",
    "http://127.0.0.1:9/cb?code=c&state=other",
    "http://127.0.0.1:9/cb#s1",
    "http://127.0.0.1:9/cb?code=c&code=d&state=s1",
    "http://127.0.0.1:9/cb?code=c&state=s1&state=s1",
    "http://127.0.0.1:9/cb?state=s1",
    "c#other",
    "c#",
    "?code=c",
    "code=c",
    "",
  ]
  assert list.filter(again, fn(text) {
      case pasted(text) {
        Again(_) -> False
        _ -> True
      }
    })
    == []
  let taken = case pasted(" c ") {
    Code(code, _) -> Ok(code)
    _ -> Error(Nil)
  }
  assert { taken == Ok("c") } == bare
}

/// A pasted callback follows the callback's rules: an error with this
/// sign-in's state ends it, and when the login names its authorization
/// server the paste must carry that server's `iss`. A form that cannot
/// carry one, `code#state` or a code alone, is not taken from a server that
/// promised it.
pub fn a_pasted_callback_is_read_as_the_callback_it_is_test() -> Nil {
  let promised = Some(oauth.Issuer("https://as.example", True))
  let quiet = Some(oauth.Issuer("https://as.example", False))
  let pasted = fn(text, issuer) {
    oauth_answer.pasted_answer(text, state, issuer, True)
  }
  let at = "http://127.0.0.1:9/cb?"
  let assert Ends(_) = pasted(at <> "error=access_denied&state=s1", None)
  assert pasted(
      at <> "error=access_denied&state=s1&iss=https://evil.example",
      promised,
    )
    == Foreign
  assert pasted(at <> "code=c&state=s1&iss=https://evil.example", quiet)
    == Foreign
  assert pasted(at <> "code=c&state=s1", promised) == Foreign
  assert pasted(at <> "code=c&state=s1&iss=https://as.example", promised)
    == Code("c", Some("https://as.example"))
  let assert Again(_) = pasted("c#s1", promised)
  let assert Again(_) = pasted("c", promised)
  assert pasted("c#s1", quiet) == Code("c", None)
}

pub fn a_paste_login_offers_only_the_manual_flow_test() -> Nil {
  let login =
    oauth.Login(
      "fake",
      "fake",
      "",
      oauth.Model,
      "fake",
      oauth.Paste,
      fn(_) { Ok("") },
      fn(_, _, _) { Error("unused") },
      fn(_) { oauth.Account("", "", "", False, None, None, False, None, None) },
      None,
      None,
    )
  assert oauth.flows(login) == ["manual"]
  let named =
    oauth.Login(
      ..login,
      issuer: Some(oauth.Issuer("https://as.example", False)),
    )
  assert oauth.flows(named) == []
}

/// A login that names its authorization server offers no manual flow, so no
/// client can start one whose code alone skips the `iss` check; a device
/// login offers only its own.
pub fn a_login_that_names_its_server_offers_no_manual_flow_test() -> Nil {
  let login =
    oauth.Login(
      "fake",
      "fake",
      "",
      oauth.Model,
      "fake",
      oauth.Callback("127.0.0.1", 0, "/cb", [0]),
      fn(_) { Ok("") },
      fn(_, _, _) { Error("unused") },
      fn(_) { oauth.Account("", "", "", False, None, None, False, None, None) },
      None,
      None,
    )
  assert oauth.flows(login) == ["browser", "manual"]
  let named =
    oauth.Login(
      ..login,
      issuer: Some(oauth.Issuer("https://as.example", False)),
    )
  assert oauth.flows(named) == ["browser"]
}
