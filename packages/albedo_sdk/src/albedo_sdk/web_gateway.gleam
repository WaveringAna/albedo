//// The operator's running local web gateway, as published by the CLI.

import albedo_ports/subprocess
import albedo_sdk/settings
import albedo_sdk/settings_store
import gleam/dynamic/decode
import gleam/int
import gleam/option.{None}
import gleam/result

pub fn origin() -> Result(String, Nil) {
  use manifest <- result.try(
    settings_store.read_json(settings.home() <> "/web.json")
    |> result.replace_error(Nil),
  )
  let decoder = {
    use pid <- decode.field("pid", decode.int)
    use url <- decode.field("url", decode.string)
    use origin <- decode.optional_field("origin", "", decode.string)
    decode.success(#(pid, url, origin))
  }
  use #(pid, url, origin) <- result.try(
    decode.run(manifest, decoder) |> result.replace_error(Nil),
  )
  let chosen = case origin {
    "" -> url
    _ -> origin
  }
  use kill <- result.try(subprocess.on_path("kill"))
  case pid > 0 && chosen != "" {
    False -> Error(Nil)
    True ->
      case
        subprocess.run(kill, ["-0", int.to_string(pid)], None, [], 1000, None)
      {
        subprocess.Exited(0, _) -> Ok(chosen)
        _ -> Error(Nil)
      }
  }
}
