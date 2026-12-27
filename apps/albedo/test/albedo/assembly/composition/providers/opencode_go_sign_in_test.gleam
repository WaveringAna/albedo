//// Fixed native compatibility vectors through the device-flow callback cover
//// Unicode organization selection and numeric expiry rounding without exporting
//// the provider's private builders. E2E checks the saved sign-in and lookup timing.

import albedo/support/sdk_peer
import albedo_clock
import albedo_ext_opencode_go/accounts
import albedo_sdk/credentials
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/list

fn token(
  refresh: String,
  org: String,
  expires: dynamic.Dynamic,
) -> dict.Dict(String, dynamic.Dynamic) {
  dict.from_list([
    #("access_token", dynamic.string("access")),
    #("refresh_token", dynamic.string(refresh)),
    #("org_id", dynamic.string(org)),
    #("expires_in", expires),
  ])
}

pub fn organizations_and_identity_preserve_native_choices_test() -> Nil {
  let orgs =
    "[{\"id\":\"b2\",\"name\":\"beta\"},{\"id\":\"a1\",\"name\":\"Alpha\"},{\"id\":\"a0\",\"name\":\"alpha\"},{\"id\":\"z\",\"name\":\"Ärger\"},{\"id\":\"c\",\"name\":\"Zed\"}]"
  use server <- sdk_peer.with_responses("OPENCODE_CONSOLE_SERVER", [
    #("/api/user", 200, "{\"id\":7,\"email\":\"a@b.test\"}"),
    #("/api/orgs", 200, orgs),
  ])
  list.each(
    [#("", "a0", "alpha"), #("b2", "b2", "beta"), #("missing", "missing", "")],
    fn(case_) {
      let assert Ok(saved) =
        accounts.device_flow().credential(token(
          "refresh",
          case_.0,
          dynamic.int(120),
        ))
      assert dict.get(saved, "accountId") == Ok(dynamic.string(case_.1))
      assert dict.get(saved, "orgId") == Ok(dynamic.string(case_.1))
      assert dict.get(saved, "orgName")
        == case case_.2 {
          "" -> Error(Nil)
          name -> Ok(dynamic.string(name))
        }
      assert dict.get(saved, "email") == Ok(dynamic.string("a@b.test"))
      assert dict.get(saved, "server") == Ok(dynamic.string(server))
    },
  )
}

pub fn expiry_seconds_preserve_positive_input_rounding_test() -> Nil {
  use _ <- sdk_peer.with_responses("OPENCODE_CONSOLE_SERVER", [
    #("/api/user", 200, "{}"),
    #("/api/orgs", 200, "[]"),
  ])
  list.each(
    [
      #(dynamic.int(120), 120),
      #(dynamic.int(0), 3600),
      #(dynamic.int(-5), 3600),
      #(dynamic.float(2.6), 3),
      #(dynamic.float(0.3), 0),
      #(dynamic.float(-1.0), 3600),
      #(dynamic.string("60"), 3600),
      #(dynamic.nil(), 3600),
    ],
    fn(case_) {
      let before = albedo_clock.system_ms()
      let assert Ok(saved) =
        accounts.device_flow().credential(token("refresh", "", case_.0))
      let after = albedo_clock.system_ms()
      let assert Ok(raw) = dict.get(saved, "expires")
      let assert Ok(expires) = decode.run(raw, decode.int)
      assert expires >= before + case_.1 * 1000 - 60_000
      assert expires <= after + case_.1 * 1000 - 60_000
      assert dict.get(saved, "accountId")
        == Ok(dynamic.string(credentials.fingerprint("refresh")))
    },
  )
  let assert Error(_) =
    accounts.device_flow().credential(token("", "", dynamic.int(1)))
  Nil
}
