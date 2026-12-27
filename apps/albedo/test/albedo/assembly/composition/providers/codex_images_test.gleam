//// The credential-bearing transport rejects destination confusion before
//// opening a socket. Native calls exercise the boundary even if settings
//// validation is bypassed; no credential store or external provider is
//// involved.

import albedo_env
import albedo_ext_codex/images
import albedo_protect
import gleam/list
import gleam/option.{None, Some}

const endpoint = "ALBEDO_TEST_CODEX_IMAGE_ENDPOINT"

fn rejected(url: String, token: String, account: String) -> Nil {
  let assert Error(_) = images.post(url, token, account, "s", "c", "{}") as url
  Nil
}

pub fn credential_destination_test() -> Nil {
  let previous = albedo_env.lookup(endpoint)
  albedo_protect.finally(destinations, fn() {
    case previous {
      Some(value) -> albedo_env.set(endpoint, value)
      None -> albedo_env.unset(endpoint)
    }
  })
}

fn destinations() -> Nil {
  albedo_env.unset(endpoint)
  list.each(
    [
      "https://example.invalid/backend-api/codex/images/generations",
      "http://127.0.0.1:1/images/generations",
      "https://chatgpt.com@127.0.0.1/backend-api/codex/images/generations",
      "https://chatgpt.com:444/backend-api/codex/images/generations",
      "https://chatgpt.com/backend-api/codex/images/generations?other=1",
      "https://chatgpt.com/backend-api/codex/images/generations#other",
      "https://chatgpt.com/other/images/generations",
    ],
    rejected(_, "private-token", "private-account"),
  )
  let url = "https://chatgpt.com/backend-api/codex/images/generations"
  albedo_env.set(endpoint, "http://127.0.0.1:1")
  rejected(url, "private-token", "image-fixture-account")
  rejected(url, "image-fixture-access", "private-account")
  list.each(
    [
      "https://example.invalid", "http://127.0.0.1:1?x=1",
      "http://user@127.0.0.1:1", "http://127.0.0.1:1#x",
    ],
    fn(value) {
      albedo_env.set(endpoint, value)
      rejected(url, "image-fixture-access", "image-fixture-account")
    },
  )
}
