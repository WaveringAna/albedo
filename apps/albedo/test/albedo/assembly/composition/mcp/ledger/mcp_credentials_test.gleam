// Private regular-file validation guards symlink and permissions attacks on MCP credentials.
import albedo/support/scratch
import albedo_ext_mcp/configuration/secrets
import albedo_file
import albedo_file/info
import albedo_sdk/credentials
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/string
import gleeunit/should

fn secret(home: String, name: String) -> Result(dynamic.Dynamic, String) {
  secrets.server_at(home, name)
}

pub fn credentials_require_private_regular_file_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  secret(home, "docs") |> should.be_ok
  let _ =
    scratch.write(
      home,
      "creds.json",
      "{\"mcp\":{\"docs\":{\"bearerToken\":\"never-log\"}}}",
    )
  scratch.chmod(home, "creds.json", 420)
  secret(home, "docs") |> should.be_error
  scratch.chmod(home, "creds.json", 384)
  secret(home, "docs") |> should.be_ok
  let _ = scratch.write(home, "replacement", "{}")
  scratch.replace_with_symlink(home, "replacement", "creds.json")
  secret(home, "docs") |> should.be_error
  scratch.cleanup(root)
}

/// Regression: the shared writer saves a `creds.json` of up to 2 MiB, and other
/// extensions' secrets (webhook keys, bot tokens) can push it past 1 MiB. MCP
/// used to refuse such a file, so its servers failed to prepare.
pub fn credentials_read_a_file_the_shared_writer_saved_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let assert Ok(Nil) =
    credentials.update_section(home, "mcp", fn(_) {
      Ok(
        dict.from_list([
          #(
            "docs",
            dynamic.properties([
              #(dynamic.string("bearerToken"), dynamic.string("never-log")),
            ]),
          ),
        ]),
      )
    })
  let assert Ok(Nil) =
    credentials.update_section(home, "webhooks", fn(_) {
      Ok(
        dict.from_list([
          #("padding", dynamic.string(string.repeat("k", 1_200_000))),
        ]),
      )
    })
  let assert Ok(found) = info.read_link(albedo_file.join(home, "creds.json"))
  assert found.size > 1_048_576
  let assert Ok(saved) = secret(home, "docs")
  assert decode.run(saved, decode.at(["bearerToken"], decode.string))
    == Ok("never-log")
  scratch.cleanup(root)
}
