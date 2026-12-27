//// Legacy rows can be incomplete or malformed, while request decoders require
//// usable credentials. Pin login fallback semantics without real sign-in.

import albedo_ext_claude/accounts as claude
import albedo_ext_opencode_go/accounts as go
import albedo_sdk/credentials
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json

fn row(text: String) -> dynamic.Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

pub fn go_present_refresh_stops_token_fallback_test() -> Nil {
  assert go.login_identity(row("{\"access\":\"token\"}"))
    == credentials.fingerprint("token")
  assert go.login_identity(row("{\"refresh\":\"\",\"access\":\"token\"}")) == ""
  assert go.login_identity(row("{\"refresh\":null,\"access\":\"token\"}")) == ""
  assert go.login_identity(row("{\"apiKey\":\"key\"}"))
    == credentials.fingerprint("key")
  assert go.login_identity(row("{\"key\":\"key\"}"))
    == credentials.fingerprint("key")
}

pub fn go_account_and_organization_determine_login_identity_test() -> Nil {
  let credential =
    row(
      "{\"accountId\":\"user\",\"orgId\":\"org\",\"email\":\"me\",\"orgName\":\"team\",\"label\":\"saved label\"}",
    )
  assert go.login_identity(credential) == "user:org"
  assert go.login_label(credential) == "me · team"
  assert go.login_identity(row("{\"accountId\":\"same\",\"orgId\":\"same\"}"))
    == "same"
}

pub fn claude_present_identity_stops_fallback_test() -> Nil {
  assert claude.login_identity(row("{\"refresh\":\"token\"}"))
    == credentials.fingerprint("token")
  assert claude.login_identity(row("{\"email\":\"me\",\"refresh\":\"token\"}"))
    == "me"
  assert claude.login_identity(row("{\"accountId\":\"\",\"email\":\"me\"}"))
    == ""
  assert claude.login_identity(row("{\"accountId\":123,\"email\":\"me\"}"))
    == ""
  assert claude.login_identity(row("{\"accountId\":\"id\",\"refresh\":123}"))
    == "id"
}
