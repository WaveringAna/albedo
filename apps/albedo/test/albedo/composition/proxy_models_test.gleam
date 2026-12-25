//// The proxy lists each model with the input modalities a client can send
//// through it, under `architecture`, so OpenAI-compatible clients send images
//// and audio only to a route that carries them: the catalog's modalities,
//// less those the route's upstream refuses and those the proxy takes no part
//// for. A model no catalog knows, or whose upstream does not resolve, has no
//// `architecture`, and the client keeps its own fallback.

import albedo/runtime
import albedo/support/daemon_fixture
import albedo/support/scratch
import albedo_ext_proxy/extension as proxy
import albedo_model as types
import albedo_sdk/extension
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/http
import gleam/http/request
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import mist

const wire = "fixture-wire"

const hearing = "hearing"

const unknown = "unknown-to-every-catalog"

pub fn listing_names_the_inputs_each_route_carries_test() -> Nil {
  let home = scratch.directory("proxy-models-")
  let _ =
    scratch.write(
      home,
      "config.json",
      "{\"accountsVersion\":2,\"providers\":{"
        <> string.join(
        list.map(["wav", "ogg", "blind", "signed-out"], profile(_, hearing)),
        ",",
      )
        <> "}}",
    )
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [fixture()])
  let daemon = daemon_fixture.daemon(home, host)

  let assert Ok(listed) =
    json.parse(get(daemon, ["v1", "models"]), {
      use data <- decode.field("data", decode.list(model()))
      decode.success(data)
    })
  // The proxy takes no video part, and `input_audio` names no ogg.
  assert list.key_find(listed, "wav/" <> hearing)
    == Ok(Some(["text", "image", "audio"]))
  assert list.key_find(listed, "ogg/" <> hearing) == Ok(Some(["text", "image"]))
  assert list.key_find(listed, "blind/" <> hearing)
    == Ok(Some(["text", "audio"]))
  assert list.key_find(listed, "signed-out/" <> hearing) == Ok(None)

  assert json.parse(get(daemon, ["v1", "models", "blind", hearing]), model())
    == Ok(#("blind/" <> hearing, Some(["text", "audio"])))
  assert json.parse(get(daemon, ["v1", "models", "wav", unknown]), model())
    == Ok(#("wav/" <> unknown, None))
  runtime.stop(host)
  scratch.cleanup(home)
}

/// A saved profile `name` of the fixture wire with no endpoint of its own,
/// whose model is `model`.
fn profile(name: String, model: String) -> String {
  "\""
  <> name
  <> "\":{\"extension\":\""
  <> wire
  <> "\",\"model\":\""
  <> model
  <> "\",\"protocol\":\"chat_completions\"}"
}

/// An entry's id and its `architecture.input_modalities`, checking that the
/// proxy writes `text` as the only output beside them.
fn model() -> decode.Decoder(#(String, option.Option(List(String)))) {
  use id <- decode.field("id", decode.string)
  use inputs <- decode.optional_field(
    "architecture",
    None,
    decode.optional({
      use inputs <- decode.field("input_modalities", decode.list(decode.string))
      use outputs <- decode.field(
        "output_modalities",
        decode.list(decode.string),
      )
      case outputs {
        ["text"] -> decode.success(inputs)
        _ -> decode.failure(inputs, "text output")
      }
    }),
  )
  decode.success(#(id, inputs))
}

fn get(daemon: extension.Daemon, path: List(String)) -> String {
  let assert Ok(service) = extension.service([proxy.extension()], "proxy")
  let req =
    request.new()
    |> request.set_method(http.Get)
    |> request.set_body(<<>>)
  let response =
    service.handle(
      daemon,
      path,
      req,
      request.new() |> request.set_body(coerce(Nil)),
    )
  assert response.status == 200
  let assert mist.Bytes(tree) = response.body
  let assert Ok(body) = bit_array.to_string(bytes_tree.to_bit_array(tree))
  body
}

/// A catalog that lists nothing and knows only that `hearing` reads every
/// kind of input, and a wire whose limits each profile names: `wav` carries
/// wav audio and mp4 video, `ogg` only ogg audio, `blind` wav audio but no
/// pictures, and `signed-out` does not resolve.
fn fixture() -> extension.Extension {
  extension.Extension(
    wire,
    "modalities for one model and a wire per profile",
    [],
    [
      extension.ModelsPlugin(extension.ModelCatalog(
        fn(id, _) {
          use <- bool.guard(id != hearing, None)
          Some(
            extension.ModelInfo(
              ..extension.blank_model(id, wire),
              input_modalities: ["text", "image", "audio", "video"],
            ),
          )
        },
        fn(_, _, _) { extension.Unlisted },
        None,
      )),
      extension.ModelProviderPlugin(
        extension.ModelProvider(
          ..extension.blank_provider(wire),
          resolve: Some(fn(context: extension.ModelContext) {
            use <- bool.guard(context.provider != wire, None)
            let images = case context.profile {
              "wav" -> Ok(#(None, ["audio/wav", "video/mp4"]))
              "ogg" -> Ok(#(None, ["audio/ogg"]))
              "blind" -> Ok(#(Some(0), ["audio/wav"]))
              _ -> Error("signed out")
            }
            Some({
              use #(max_images, media) <- result.map(images)
              upstream(
                types.ImageLimits(..types.any_images, max_images:, media:),
              )
            })
          }),
        ),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn upstream(images: types.ImageLimits) -> extension.Upstream {
  extension.Upstream(
    endpoint: "https://fixture.invalid",
    protocol: types.ChatCompletions,
    stream: fn(_, _) { Error(types.Cancelled) },
    explain: fn(_) { None },
    account: fn() { None },
    cache_marks: fn(_) { [] },
    images:,
    output: extension.NoCeiling,
    resolved_effort: None,
    model_info: None,
    count: None,
    files: None,
    keeps_threads: False,
  )
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
