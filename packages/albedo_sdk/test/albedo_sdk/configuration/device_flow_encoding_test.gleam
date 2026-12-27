//// Device flow request bodies, pinned to the bytes the native encoder sent.

import albedo_property
import albedo_sdk/oauth
import gleam/json
import gleam/uri
import qcheck

pub fn form_bodies_percent_encode_reserved_bytes_test() -> Nil {
  assert oauth.form_encode([
      #("device_code", "ab/c+d=e f:g~h"),
      #("client_id", "Iv1.b507a08c87ecfe98"),
      #("x", "é&ü*!'()"),
    ])
    == "device_code=ab%2Fc%2Bd%3De%20f%3Ag~h&client_id=Iv1.b507a08c87ecfe98&x=%C3%A9%26%C3%BC%2A%21%27%28%29"
  assert oauth.form_query([]) == ""
  assert oauth.form_query([#("a b", "c~d*e"), #("empty", "")])
    == "a+b=c%7Ed*e&empty="
  assert oauth.form_component("") == ""
  assert oauth.form_component("id:secret a*b~c") == "id%3Asecret+a*b%7Ec"
}

pub fn json_bodies_write_fields_in_name_order_test() -> Nil {
  assert oauth.json_encode([
      #("device_code", json.string("dc\"é")),
      #("client_id", json.string("opencode-cli")),
      #(
        "grant_type",
        json.string("urn:ietf:params:oauth:grant-type:device_code"),
      ),
      #("supports_org_scope", json.bool(True)),
      #("Zeta", json.int(1)),
    ])
    == "{\"Zeta\":1,\"client_id\":\"opencode-cli\",\"device_code\":\"dc\\\"é\",\"grant_type\":\"urn:ietf:params:oauth:grant-type:device_code\",\"supports_org_scope\":true}"
}

pub fn form_fields_round_trip_test_() -> albedo_property.Timed {
  use <- albedo_property.within(3600)
  use fields <- albedo_property.run(
    200,
    qcheck.list_from(qcheck.tuple2(qcheck.string(), qcheck.string())),
  )
  case fields {
    [] -> {
      assert oauth.form_encode(fields) == ""
    }
    _ -> {
      assert uri.parse_query(oauth.form_encode(fields)) == Ok(fields)
    }
  }
}
