//// Finds or downloads the real secrets model, 305 MB, and prints what
//// happens. Pass the folder to keep it in:
////
////     gleam run -m albedo_local_models/manual/secrets_model -- ~/somewhere

import albedo_env
import albedo_file
import albedo_http
import albedo_http/route
import albedo_local_models.{Checking, Downloading, File, Model, Store} as models
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/uri

fn model() -> models.Model {
  Model(
    "nekomimi-llc/egemma-pii-secrets",
    "98eba7d519b1e639d6fb4ebbe83355d6f01a6502",
    [
      File(
        "onnx/tagger.int8.onnx",
        273_273_947,
        "70847f92e0a17c5d21f835f45805fb5ba08334e37890a3ad062f36c30c9bd2eb",
      ),
      File(
        "tokenizer/tokenizer.json",
        32_170_510,
        "4d777ef5bdc1aa36227abdfb77c3e49e7b9c892d16e1b6bda41c393504828be4",
      ),
    ],
  )
}

pub fn main() -> Nil {
  let assert [folder] = arguments()
  let store =
    Store(
      folder: albedo_file.absolute(folder),
      caches: models.caches(None, albedo_env.get("HOME"), albedo_env.lookup),
      origin: models.hugging_face,
      connection: fn() {
        albedo_http.Options(..albedo_http.options(), route: route())
      },
      free: fn(_) { Error("not checked here") },
    )
  let look = models.look(store, model())
  io.println(case look.missing {
    0 -> "Button: Redact and preview"
    missing ->
      "Button: Download model and redact · " <> megabytes(missing) <> " MB"
  })
  let report = fn(progress) {
    case progress {
      Checking -> io.println("Checking the model")
      Downloading(done, total) ->
        io.println(
          "Downloading the model · "
          <> megabytes(done)
          <> " of "
          <> megabytes(total)
          <> " MB",
        )
    }
  }
  case models.ensure(store, model(), report) {
    Ok(found) ->
      list.each(found, fn(here) {
        io.println(string.inspect(here.owner) <> "  " <> here.path)
      })
    Error(failure) -> io.println("Stopped: " <> string.inspect(failure))
  }
}

fn megabytes(bytes: Int) -> String {
  int.to_string({ bytes + 500_000 } / 1_000_000)
}

/// The proxy in `HTTPS_PROXY`, for machines that need one.
fn route() -> route.Route {
  {
    use proxy <- result.try(uri.parse(albedo_env.get("HTTPS_PROXY")))
    case proxy {
      uri.Uri(host: Some(host), port: Some(port), ..) ->
        Ok(route.Proxy(route.HttpConnect, host, port))
      _ -> Error(Nil)
    }
  }
  |> result.unwrap(route.Direct)
}

@external(erlang, "init", "get_plain_arguments")
fn plain_arguments() -> List(List(Int))

fn arguments() -> List(String) {
  use argument <- list.filter_map(plain_arguments())
  list.try_map(argument, string.utf_codepoint)
  |> result.map(string.from_utf_codepoints)
}
