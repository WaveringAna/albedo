//// How many tokens something takes, as a typed fact: a number the provider
//// gave, from its count endpoint or the usage it reported, or an estimate
//// this module made, labelled with the correction it used.
////
//// This is the one place albedo estimates tokens, and only for what no
//// provider number covers yet: rows a route without a count endpoint has not
//// sent, rows written before calls were linked, and stored summaries no call
//// is linked to. The estimate is a crude length measure multiplied by a
//// correction learned from the provider's own reported usage on the same
//// route and model (see `observe`), so it drifts toward the provider's
//// numbers and never stands in for one that exists. Nothing else turns
//// lengths into tokens.

import albedo_model as types
import albedo_process/memo
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option}
import gleam/string
import gleam/string_tree

/// Where a measured number came from.
pub type Source {
  /// The provider's count endpoint, asked about this very request.
  CountEndpoint
  /// The usage the provider reported for calls that carried it.
  ReportedUsage
}

pub type Size {
  Measured(tokens: Int, source: Source)
  /// A crude length estimate times `correction`, for what no provider
  /// number covers.
  Estimated(tokens: Int, correction: Correction)
}

/// Provider tokens per thousand crude ones on one route and model.
pub type Correction {
  /// Fewer than `settled` reports: the largest ratio seen, or the prior
  /// before any, so an early estimate errs high.
  Provisional(per_mille: Int, reports: Int)
  /// A moving average of the ratio over the route's reports.
  Calibrated(per_mille: Int)
}

/// How a mix of sizes adds up: what providers measured and what was
/// estimated, kept apart so whoever shows it can say which is which.
/// `counted` says the measured part came from a count endpoint.
pub type Total {
  Total(
    measured: Int,
    counted: Bool,
    estimated: Int,
    correction: Option(Correction),
  )
}

pub fn tokens(size: Size) -> Int {
  case size {
    Measured(tokens, _) | Estimated(tokens, _) -> tokens
  }
}

pub fn total(sizes: List(Size)) -> Total {
  list.fold(sizes, Total(0, False, 0, option.None), fn(sum, size) {
    case size {
      Measured(tokens, source) ->
        Total(
          ..sum,
          measured: sum.measured + tokens,
          counted: sum.counted || source == CountEndpoint,
        )
      Estimated(tokens, correction) ->
        Total(
          ..sum,
          estimated: sum.estimated + tokens,
          correction: option.Some(correction),
        )
    }
  })
}

/// A total as the wire shows it: the tokens, then the part providers
/// measured and the part that was estimated, each null when it is nothing.
pub fn total_json(total: Total) -> json.Json {
  let measured = case total.measured > 0 || total.counted {
    True ->
      json.object([
        #("tokens", json.int(int.max(0, total.measured))),
        #(
          "source",
          json.string(case total.counted {
            True -> "count_endpoint"
            False -> "reported_usage"
          }),
        ),
      ])
    False -> json.null()
  }
  let estimated = case total.estimated > 0 {
    True ->
      json.object([
        #("tokens", json.int(total.estimated)),
        #("correction", json.nullable(total.correction, correction_json)),
      ])
    False -> json.null()
  }
  json.object([
    #("tokens", json.int(int.max(0, total_tokens(total)))),
    #("measured", measured),
    #("estimated", estimated),
  ])
}

fn correction_json(correction: Correction) -> json.Json {
  case correction {
    Provisional(per_mille, reports) ->
      json.object([
        #("state", json.string("provisional")),
        #("per_mille", json.int(per_mille)),
        #("reports", json.int(reports)),
      ])
    Calibrated(per_mille) ->
      json.object([
        #("state", json.string("calibrated")),
        #("per_mille", json.int(per_mille)),
        #("reports", json.null()),
      ])
  }
}

pub fn total_tokens(total: Total) -> Int {
  total.measured + total.estimated
}

pub fn describe_total(total: Total) -> String {
  let measured = case total.measured, total.counted {
    0, _ -> "no provider numbers"
    _, True -> "counted by the provider"
    _, False -> "from the provider's reported usage"
  }
  case total.estimated, total.correction {
    0, _ -> measured
    estimated, option.Some(correction) ->
      measured
      <> "; "
      <> int.to_string(estimated)
      <> " estimated, "
      <> describe_correction(correction)
    estimated, option.None ->
      measured <> "; " <> int.to_string(estimated) <> " estimated"
  }
}

fn describe_correction(correction: Correction) -> String {
  case correction {
    Provisional(per_mille, reports) ->
      "provisional correction x"
      <> per_mille_text(per_mille)
      <> " after "
      <> int.to_string(reports)
      <> " report(s)"
    Calibrated(per_mille) ->
      "corrected x" <> per_mille_text(per_mille) <> " from reported usage"
  }
}

fn per_mille_text(per_mille: Int) -> String {
  int.to_string(per_mille / 1000)
  <> "."
  <> string.pad_start(int.to_string(per_mille % 1000 / 10), 2, "0")
}

/// Reports needed before the moving average replaces the ceiling.
const settled = 3

/// The correction before a route has reported anything: half again the
/// crude measure, so an unknown route is priced high rather than low.
const prior = 1500

/// The route a correction is learned for: where the requests go, and the
/// model that reads them. `clips` prices a clip in tokens where the model's
/// facts give a rate; a clip it does not price is measured by its bytes.
pub type Route {
  Route(
    endpoint: String,
    model: String,
    clips: fn(types.Image) -> option.Option(Int),
  )
}

pub fn by_bytes(_clip: types.Image) -> option.Option(Int) {
  option.None
}

/// A route's moving average ratio, the largest ratio seen, and how many
/// reports taught them.
type Learned =
  #(Int, Int, Int)

fn learned() -> memo.Memo(Learned) {
  memo.new("size_corrections", {
    use average <- decode.field(0, decode.int)
    use ceiling <- decode.field(1, decode.int)
    use reports <- decode.field(2, decode.int)
    decode.success(#(average, ceiling, reports))
  })
}

const remembered = 604_800_000

fn key(route: Route) -> String {
  route.endpoint <> "\n" <> route.model
}

/// The correction `route` has learned so far.
pub fn correction(route: Route) -> Correction {
  case memo.get(learned(), key(route)) {
    Error(Nil) -> Provisional(prior, 0)
    Ok(#(_, ceiling, reports)) if reports < settled ->
      Provisional(int.max(ceiling, prior), reports)
    Ok(#(average, _, _)) -> Calibrated(average)
  }
}

/// Learns from one call on `route`: the provider reported `input` tokens for
/// a request whose instructions, tools and inputs were `request`.
pub fn observe(route: Route, input: Int, request: types.Request) -> Nil {
  let crude = crude_request(request, route.clips)
  case crude > 0 && input > 0 {
    False -> Nil
    True -> {
      // Bounded, so one odd report cannot run the estimate away: never below
      // the crude measure (an undercount is what overfills a window), never
      // past four times it.
      let ratio = int.clamp(input * 1000 / crude, min: 1000, max: 4000)
      let next = case memo.get(learned(), key(route)) {
        Error(Nil) -> #(ratio, ratio, 1)
        Ok(#(average, ceiling, reports)) -> #(
          { average * 7 + ratio * 3 } / 10,
          int.max(ceiling, ratio),
          reports + 1,
        )
      }
      memo.put_for(learned(), key(route), next, remembered)
    }
  }
}

/// The estimate for `inputs` on `route`, for inputs no provider number covers.
pub fn estimate(route: Route, inputs: List(types.Input)) -> Size {
  let correction = correction(route)
  Estimated(
    list.fold(inputs, 0, fn(sum, input) {
      sum + crude_input(input, route.clips)
    })
      * per_mille(correction)
      / 1000,
    correction,
  )
}

/// The estimate for a request of `instructions`, `tools` and `inputs` on
/// `route`, for a request no provider number covers.
pub fn estimate_request(
  route: Route,
  instructions: String,
  tools: List(types.Tool),
  inputs: List(types.Input),
) -> Size {
  let correction = correction(route)
  Estimated(
    crude_request(
      types.Request(
        route.model,
        option.Some(instructions),
        inputs,
        tools,
        option.None,
        types.defaults,
      ),
      route.clips,
    )
      * per_mille(correction)
      / 1000,
    correction,
  )
}

fn per_mille(correction: Correction) -> Int {
  case correction {
    Provisional(per_mille, _) | Calibrated(per_mille) -> per_mille
  }
}

// The crude measure: four bytes a token, a little framing per item, images
// by 512-pixel tiles, and clips at their route's rate. A clip its route does
// not price costs a token per 400 bytes, between compressed speech and a
// lightly compressed video. Only `estimate` and `observe` read it, the one
// through the correction the other learns.

fn crude_request(
  request: types.Request,
  clips: fn(types.Image) -> option.Option(Int),
) -> Int {
  crude_text(option.unwrap(request.instructions, ""))
  + list.fold(request.tools, 0, fn(sum, tool) {
    sum
    + crude_text(tool.name)
    + crude_text(tool.description)
    + crude_bytes(string_tree.byte_size(json.to_string_tree(tool.parameters)))
  })
  + list.fold(request.input, 0, fn(sum, input) {
    sum + crude_input(input, clips)
  })
}

fn crude_text(text: String) -> Int {
  crude_bytes(string.code_unit_size(text))
}

fn crude_bytes(bytes: Int) -> Int {
  { bytes + 3 } / 4
}

fn crude_input(
  input: types.Input,
  clips: fn(types.Image) -> option.Option(Int),
) -> Int {
  case input {
    types.User(text) | types.Assistant(text) -> crude_text(text) + 12
    types.UserImage(text, images) ->
      crude_text(text) + crude_images(images, clips) + 12
    types.ToolOutput(id, output, images) ->
      crude_bytes(string.code_unit_size(id) + string.code_unit_size(output))
      + crude_images(images, clips)
      + 12
    types.Replay(item) -> crude_bytes(types.replay_bytes(item)) + 12
  }
}

fn crude_images(
  images: List(types.Image),
  clips: fn(types.Image) -> option.Option(Int),
) -> Int {
  list.fold(images, 0, fn(sum, image) { sum + crude_image(image, clips) })
}

/// What one picture or clip adds to the crude measure of a request on
/// `route`, before any correction.
pub fn image_tokens(route: Route, image: types.Image) -> Int {
  crude_image(image, route.clips)
}

fn crude_image(
  image: types.Image,
  clips: fn(types.Image) -> option.Option(Int),
) -> Int {
  let #(_, width, height, bytes) = types.image_meta(image)
  case types.media_kind(image) {
    types.Picture -> 20 + picture_tokens(width, height)
    _ -> 20 + option.lazy_unwrap(clips(image), fn() { bytes / 400 })
  }
}

/// Leaves out the route's correction, which is learned mostly from text and
/// moves with every call.
pub fn picture_tokens(width: Int, height: Int) -> Int {
  85 + 170 * tiles(width) * tiles(height)
}

fn tiles(pixels: Int) -> Int {
  { pixels + 511 } / 512
}
