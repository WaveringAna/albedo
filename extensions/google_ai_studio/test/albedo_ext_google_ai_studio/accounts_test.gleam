//// Which key a plain AI Studio profile, one that names no account, sends.
//// The defects: a key saved for another endpoint sent to this one, which
//// leaks it and the conversation to another host; a process environment
//// key sent to a custom endpoint; the user's saved selection ignored; a
//// rate-limited key chosen while another is available; and GOOGLE_API_KEY
//// not preferred over GEMINI_API_KEY. Selection reads the settings files and
//// the process environment, so each case writes a scratch home.

import albedo_env
import albedo_ext_google_ai_studio/accounts
import albedo_property
import albedo_sdk/key_accounts
import albedo_sdk/key_environment
import albedo_sdk/mail
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import qcheck.{type Generator}

const native = "https://generativelanguage.googleapis.com/v1beta"

const custom = "https://studio-proxy.test/v1beta"

const other = "https://elsewhere.test/v1beta"

type Saved {
  Saved(key: String, endpoint: String, selected: Bool, limited: Bool)
}

type Case {
  Case(profile_endpoint: String, saved: List(Saved), google: Bool, gemini: Bool)
}

pub fn a_plain_profile_sends_a_key_meant_for_its_endpoint_test() -> Nil {
  use case_ <- albedo_property.run(150, case_())
  use home <- scratch(case_)
  let got =
    accounts.select(home, "studio", "session", key_environment.empty())
    |> option.from_result
    |> option.map(key_accounts.key)
  assert got == expected(case_)
}

/// Model discovery for the profile's endpoint asks with a saved key for that
/// endpoint, the selected one first, else an environment key at Google's own
/// endpoint. A rate limit does not matter to a listing.
pub fn discovery_asks_only_with_a_key_for_its_endpoint_test() -> Nil {
  use case_ <- albedo_property.run(150, case_())
  use home <- scratch(case_)
  let endpoint = case case_.profile_endpoint {
    "" -> native
    other -> other
  }
  let saved =
    list.filter(case_.saved, fn(saved) {
      case saved.endpoint {
        "" -> native
        other -> other
      }
      == endpoint
    })
  let want = case list.find(saved, fn(saved) { saved.selected }), saved {
    Ok(saved), _ | _, [saved, ..] -> Some(saved.key)
    _, [] ->
      case endpoint == native, case_.google, case_.gemini {
        True, True, _ -> Some("google-env")
        True, False, True -> Some("gemini-env")
        _, _, _ -> None
      }
  }
  assert accounts.discovery_key(home, endpoint, key_environment.empty()) == want
}

/// The rule in `accounts.select`: saved keys for the profile's endpoint, the
/// selected ones among them when any is selected, then the environment keys
/// at Google's own endpoint; the first not rate limited, else the first.
fn expected(case_: Case) -> Option(String) {
  let endpoint = case case_.profile_endpoint {
    "" -> native
    other -> other
  }
  let saved =
    list.filter(case_.saved, fn(saved) {
      case saved.endpoint {
        "" -> native
        other -> other
      }
      == endpoint
    })
  let saved = case list.filter(saved, fn(saved) { saved.selected }) {
    [] -> saved
    chosen -> chosen
  }
  let environment = case endpoint == native {
    True ->
      list.flatten([
        case case_.google {
          True -> [Saved("google-env", "", False, False)]
          False -> []
        },
        case case_.gemini {
          True -> [Saved("gemini-env", "", False, False)]
          False -> []
        },
      ])
    False -> []
  }
  let candidates = list.append(saved, environment)
  list.append(list.filter(candidates, fn(saved) { !saved.limited }), candidates)
  |> list.first
  |> option.from_result
  |> option.map(fn(saved) { saved.key })
}

fn case_() -> Generator(Case) {
  let endpoint = pick(["", native, custom, other])
  let saved = {
    use endpoint <- qcheck.bind(endpoint)
    use selected <- qcheck.bind(qcheck.bool())
    use limited <- qcheck.map(qcheck.bool())
    #(endpoint, selected, limited)
  }
  use profile_endpoint <- qcheck.bind(pick(["", custom]))
  use saved <- qcheck.bind(qcheck.generic_list(saved, qcheck.bounded_int(0, 4)))
  use google <- qcheck.bind(qcheck.bool())
  use gemini <- qcheck.map(qcheck.bool())
  let saved =
    list.index_map(saved, fn(saved, i) {
      Saved("saved-" <> int.to_string(i), saved.0, saved.1, saved.2)
    })
  Case(profile_endpoint, saved, google, gemini)
}

fn pick(choices: List(String)) -> Generator(String) {
  qcheck.bounded_int(0, list.length(choices) - 1)
  |> qcheck.map(fn(index) {
    let assert Ok(choice) = list.drop(choices, index) |> list.first
    choice
  })
}

/// A home with one plain `studio` profile and the case's saved keys, and the
/// case's environment keys set for the duration of `run`.
fn scratch(case_: Case, run: fn(String) -> Nil) -> Nil {
  let home = "/tmp/albedo-studio-accounts-test-" <> mail.new_id()
  let _ = make_dir(home)
  write(
    home,
    "config.json",
    json.object([
      #("accountsVersion", json.int(2)),
      #(
        "providers",
        json.object([
          #(
            "studio",
            json.object([
              #("extension", json.string("google-ai-studio")),
              #("baseUrl", json.string(case_.profile_endpoint)),
            ]),
          ),
        ]),
      ),
    ]),
  )
  write(
    home,
    "creds.json",
    json.object([
      #(
        "accounts",
        json.object([
          #(
            "google-ai-studio",
            json.array(case_.saved, fn(saved) {
              json.object([
                #("_albedo_account_id", json.string(saved.key)),
                #("type", json.string("key")),
                #("apiKey", json.string(saved.key)),
                #("endpoint", json.string(saved.endpoint)),
                #("label", json.string(saved.key)),
                #("selected", json.bool(saved.selected)),
                #(
                  "limitedUntil",
                  json.int(case saved.limited {
                    True -> 4_102_444_800_000
                    False -> 0
                  }),
                ),
              ])
            }),
          ),
        ]),
      ),
    ]),
  )
  let previous = #(
    albedo_env.lookup("GOOGLE_API_KEY"),
    albedo_env.lookup("GEMINI_API_KEY"),
  )
  set("GOOGLE_API_KEY", case case_.google {
    True -> Some("google-env")
    False -> None
  })
  set("GEMINI_API_KEY", case case_.gemini {
    True -> Some("gemini-env")
    False -> None
  })
  run(home)
  set("GOOGLE_API_KEY", previous.0)
  set("GEMINI_API_KEY", previous.1)
  let _ = del_dir_r(home)
  Nil
}

fn set(variable: String, value: Option(String)) -> Nil {
  case value {
    Some(value) -> albedo_env.set(variable, value)
    None -> albedo_env.unset(variable)
  }
}

fn write(home: String, file: String, value: json.Json) -> Nil {
  let _ = write_file(home <> "/" <> file, json.to_string(value))
  Nil
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
