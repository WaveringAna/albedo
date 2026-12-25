//// A route's model facts come from the provider that serves it, whatever
//// order the catalogs load in, and compaction weighs the images that route
//// sends rather than asking a catalog again. A picture count from the model
//// facts holds every request the route streams, the stricter of it and the
//// wire's winning, and only the outbound copy loses pictures.

import albedo/composition/extensions
import albedo/runtime
import albedo/session/session_fixture
import albedo_ext_snapcompact/extension as snapcompact
import albedo_model as types
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/transcript
import gleam/bool
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const model = "shared-model"

pub fn the_serving_provider_describes_its_model_in_any_load_order_test() -> Nil {
  use order <- list.each([[provider(), generic()], [generic(), provider()]])
  let #(host, upstream) = bound(order)
  let assert Some(info) = upstream.model_info
  assert info.provider == "fixture-provider"
  assert upstream.images.max_images == types.any_images.max_images
  runtime.stop(host)
}

pub fn snapcompact_folds_for_the_images_its_route_sends_test() -> Nil {
  let #(host, upstream) = bound([generic(), provider()])
  let history =
    list.flat_map(["first", "second", "third", "fourth"], fn(topic) {
      [
        types.User(topic <> " " <> string.repeat("q", 4000)),
        types.Assistant(topic <> " answer " <> string.repeat("a", 4000)),
      ]
    })
  let compact = fn(id: String, route: extension.Upstream) {
    session_fixture.create(host, id, "/tmp")
    let assert Ok(session) = runtime.open_session(host, id, "/tmp")
    let assert Ok(folded) =
      runtime.prepare_view_scoped(
        host,
        runtime.prepared(session),
        model,
        model,
        Some(route),
        "",
        fn(_) { Ok(compaction.Summary("text summary", False, None)) },
        list.index_map(history, fn(input, index) {
          transcript.Entry(
            input,
            None,
            None,
            None,
            Some(transcript.SourceRef("s", index + 1)),
            None,
            True,
          )
        }),
        True,
        fn(_) { Nil },
        compaction.unprojected,
        fn() { False },
        None,
        compaction.no_lifecycle,
      )
    compaction.row_inputs(folded.rows)
  }
  let assert [types.UserImage(_, [_, ..]), ..] = compact("visual", upstream)
  let text_only =
    extension.Upstream(
      ..upstream,
      images: types.ImageLimits(..upstream.images, max_images: Some(0)),
    )
  let assert [types.User(summary), ..] = compact("text", text_only)
  assert string.contains(summary, "text summary")
  runtime.stop(host)
}

const fireworks = "https://api.fireworks.ai/inference/v1"

fn picture(label: String) -> types.Image {
  let assert Ok(image) =
    types.stored_image("image/png", label, 1024, fn() { Error(Nil) }, 8, 8, 700)
  image
}

fn pictures(prefix: String, count: Int) -> List(types.Image) {
  int.range(count, 0, [], fn(images, at) {
    [picture(prefix <> int.to_string(at)), ..images]
  })
}

/// 4 archive frames, 116 pictures across user turns, and a tool result
/// carrying 2: 122 pictures, newest last.
fn crowded() -> List(types.Input) {
  let frames =
    list.map(pictures("frame", 4), fn(frame) { types.UserImage("", [frame]) })
  let said =
    list.sized_chunk(pictures("user", 116), 4)
    |> list.map(types.UserImage("look", _))
  list.flatten([
    frames,
    said,
    [types.ToolOutput("call-1", "shot", pictures("tool", 2))],
  ])
}

fn carried(inputs: List(types.Input)) -> List(types.Image) {
  list.flat_map(inputs, fn(input) {
    case input {
      types.UserImage(_, images) | types.ToolOutput(_, _, images) -> images
      _ -> []
    }
  })
}

fn streamed(
  endpoint: String,
  images: types.ImageLimits,
  inputs: List(types.Input),
) -> List(types.Input) {
  let seen = process.new_subject()
  let #(host, upstream) =
    bound([serving(endpoint, images, process.send(seen, _))])
  let request = types.Request(model, None, inputs, [], None, types.defaults)
  let _ = upstream.stream(request, fn(_) { types.Continue })
  let assert Ok(sent) = process.receive(seen, 1000)
  runtime.stop(host)
  sent
}

pub fn a_fireworks_request_past_120_pictures_drops_its_oldest_12_test() -> Nil {
  let source = crowded()
  let sent = streamed(fireworks, types.any_images, source)
  assert list.drop(carried(source), 12) == carried(sent)
  let note = fn(count) {
    "\n["
    <> count
    <> " image(s) omitted: newer images fill this request's image limit]"
  }
  let #(trimmed, rest) = list.split(sent, 6)
  assert trimmed
    == list.append(
      list.repeat(types.User(note("1")), 4),
      list.repeat(types.User("look" <> note("4")), 2),
    )
  assert rest == list.drop(source, 6)
  assert list.length(carried(source)) == 122
}

pub fn a_request_at_the_count_is_sent_unchanged_test() -> Nil {
  let source = list.drop(crowded(), 2)
  assert streamed(fireworks, types.any_images, source) == source
}

pub fn the_newest_pictures_of_one_tool_result_stay_test() -> Nil {
  let said =
    list.sized_chunk(pictures("user", 108), 9)
    |> list.map(types.UserImage("look", _))
  let source = [
    types.ToolOutput("call-1", "shots", pictures("batch", 15)),
    ..said
  ]
  let sent = streamed(fireworks, types.any_images, source)
  let assert [types.ToolOutput("call-1", output, batch), ..rest] = sent
  assert batch == list.drop(pictures("batch", 15), 12)
  assert output
    == "shots\n[12 image(s) omitted: newer images fill this request's image limit]"
  assert rest == said
}

pub fn the_stricter_count_wins_and_others_stay_unbounded_test() -> Nil {
  let #(host, upstream) =
    bound([serving(fireworks, types.any_images, fn(_) { Nil })])
  assert upstream.images.max_images == Some(120)
  runtime.stop(host)
  let source = crowded()
  let anthropic = types.ImageLimits(..types.any_images, max_images: Some(100))
  assert list.length(carried(streamed(fireworks, anthropic, source))) == 92
  let looser = types.ImageLimits(..types.any_images, max_images: Some(500))
  assert list.length(carried(streamed(fireworks, looser, source))) == 110
  assert streamed("https://fixture.invalid", types.any_images, source) == source
  let text_only = types.ImageLimits(..types.any_images, max_images: Some(0))
  let sent = streamed(fireworks, text_only, source)
  assert carried(sent) == []
  let assert [types.User(first), ..] = sent
  assert first == "\n[1 image(s) omitted: this model reads text only]"
}

/// The upstream `runtime.upstream` binds for a profile of the fixture
/// provider, with `catalogs` loaded in that order.
fn bound(
  catalogs: List(extension.Extension),
) -> #(runtime.Runtime, extension.Upstream) {
  let loaded =
    list.append(catalogs, [snapcompact.memory(), snapcompact.extension()])
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(loaded, list.map(loaded, fn(item) { item.name })),
    )
  session_fixture.initialise(host)
  let assert Ok(upstream) =
    runtime.upstream(
      host,
      "",
      "/tmp",
      "",
      "fixture-provider",
      model,
      types.Responses,
      None,
      None,
      False,
      None,
    )
  #(host, upstream)
}

/// A catalog that lists every model as reading text only.
fn generic() -> extension.Extension {
  catalog("fixture-catalog", ["text"])
}

/// A provider whose own catalog says its model reads images.
fn provider() -> extension.Extension {
  serving("https://fixture.invalid", types.any_images, fn(_) { Nil })
}

fn serving(
  endpoint: String,
  images: types.ImageLimits,
  sent: fn(List(types.Input)) -> Nil,
) -> extension.Extension {
  let own = catalog("fixture-provider", ["text", "image"])
  extension.Extension(..own, plugins: [
    extension.ModelProviderPlugin(
      extension.ModelProvider(
        ..extension.blank_provider(own.name),
        resolve: Some(fn(context: extension.ModelContext) {
          use <- bool.guard(context.provider != own.name, None)
          Some(
            Ok(extension.Upstream(
              endpoint:,
              protocol: types.Responses,
              stream: fn(request: types.Request, _) {
                sent(request.input)
                Error(types.Cancelled)
              },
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
            )),
          )
        }),
      ),
    ),
    ..own.plugins
  ])
}

fn catalog(name: String, modalities: List(String)) -> extension.Extension {
  extension.Extension(
    name,
    "a catalog fixture",
    [],
    [
      extension.ModelsPlugin(extension.ModelCatalog(
        fn(id, _) {
          Some(
            extension.ModelInfo(
              ..extension.blank_model(id, name),
              context_tokens: Some(100_000),
              input_modalities: modalities,
            ),
          )
        },
        fn(_, _, _) { extension.Unlisted },
        None,
      )),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}
