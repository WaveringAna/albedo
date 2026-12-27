//// A file URI names a path the daemon reads for the client, so a malformed
//// escape must be refused rather than decoded into a different path. Hex
//// parsing that accepts a sign read `%+A` as byte 10, a newline.

import albedo/assembly/acp/acp
import gleam/option.{Some}

pub fn signed_escape_is_refused_test() -> Nil {
  assert acp.file_path("file:///tmp/a%+A") == Error("file URI has a bad escape")
  assert acp.file_path("file:///tmp/a%-1") == Error("file URI has a bad escape")
  assert acp.file_path("file:///tmp/a%0A") == Ok(Some("/tmp/a\n"))
}
