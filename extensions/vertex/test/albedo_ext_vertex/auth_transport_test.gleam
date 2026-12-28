import albedo_ext_vertex/auth

/// Nothing listens on port 1 of the loopback address.
const unreachable = "http://127.0.0.1:1/token"

pub fn a_transport_failure_keeps_its_detail_without_an_http_status_test() -> Nil {
  let assert Error(
    "Vertex token request failed: could not reach endpoint: " <> detail,
  ) =
    auth.access_token(auth.RefreshToken(
      "id",
      "secret",
      "refresh",
      unreachable,
      False,
    ))
  assert detail != ""
}
