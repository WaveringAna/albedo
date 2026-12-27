//// Binds the route a provider answered with to one model: the output ceiling,
//// the picture and clip limits, and the input the model can read.

import albedo/assembly/composition/selection
import albedo/runtime/request/media_copies
import albedo_model as types
import albedo_process/memo
import albedo_sdk/extension
import albedo_sdk/media_facts
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// `selected` are the session's extensions, whose catalogs describe `model`
/// at the upstream's endpoint, and `edge` is the longest picture edge the
/// profile allows.
pub fn bind(
  upstream: extension.Upstream,
  selected: List(extension.Extension),
  ledger: store.Store,
  provider: String,
  model: String,
  effort: Option(types.Effort),
  edge: Option(Int),
) -> extension.Upstream {
  let info =
    extension.model_info(
      selected,
      provider,
      model,
      extension.clean_endpoint(upstream.endpoint),
    )
  let images = image_limits(upstream, provider, model, info, edge)
  extension.bind_model(
    upstream,
    info,
    effort,
    images,
    fn() { output_ceiling(info) },
    media_copies.apply(ledger, images, _),
  )
}

fn image_limits(
  upstream: extension.Upstream,
  provider: String,
  model: String,
  info: Option(extension.ModelInfo),
  edge: Option(Int),
) -> types.ImageLimits {
  let images = upstream.images
  let facts =
    media_facts.lookup(provider, upstream.endpoint, model, images.frame_rate)
  let picture_limit = case reads_text_only(info) {
    True -> Some(0)
    False -> facts.max_images
  }
  let limits =
    types.ImageLimits(
      ..types.limit_pictures(images, picture_limit),
      media: read_media(info, images.media, upstream.endpoint <> "\n" <> model),
      clip_budget: int.min(images.clip_budget, types.request_clip_budget),
      max_clip_bytes: int.min(images.max_clip_bytes, types.max_clip_bytes),
      fidelity: facts.fidelity,
    )
  case edge {
    None -> limits
    Some(edge) ->
      types.ImageLimits(..limits, max_edge: int.min(edge, limits.max_edge))
  }
}

/// Whether the provider's catalog, or models.dev behind it, says the model
/// takes no images. A model no catalog describes is given the benefit of the
/// doubt, as it was before any catalog knew of it.
fn reads_text_only(info: Option(extension.ModelInfo)) -> Bool {
  case info {
    Some(info) ->
      info.input_modalities != []
      && !list.contains(info.input_modalities, "image")
    None -> False
  }
}

/// The model's catalogued output ceiling, or `extension.output_fallback`
/// without one, filled into every request that names no limit, so no wire
/// falls back to a default of its own; `extension.output_limit` clamps it to
/// the room the window leaves.
fn output_ceiling(
  info: Option(extension.ModelInfo),
) -> extension.OutputCeiling {
  let window = option.then(info, selection.raised_window)
  case info {
    Some(extension.ModelInfo(max_output_tokens: Some(tokens), ..) as info) ->
      extension.ModelCeiling(tokens, window, catalogued(info))
    _ -> extension.FallbackCeiling(window)
  }
}

/// Where a catalogued fact came from, as `/context` names it.
pub fn catalogued(info: extension.ModelInfo) -> String {
  case info.provider {
    "" -> info.source
    provider -> provider <> " " <> info.source
  }
}

/// a model missing from the catalog keeps its last clip types, not none.
fn read_media(
  info: Option(extension.ModelInfo),
  media: List(String),
  route: String,
) -> List(String) {
  case info {
    None | Some(extension.ModelInfo(input_modalities: [], ..)) ->
      memo.get(media_read(), route)
      |> result.unwrap([])
      |> list.filter(list.contains(media, _))
    Some(info) -> {
      let read =
        list.filter(media, fn(mime) {
          case mime {
            "audio/" <> _ -> list.contains(info.input_modalities, "audio")
            "video/" <> _ -> list.contains(info.input_modalities, "video")
            _ -> False
          }
        })
      memo.put_for(media_read(), route, read, media_read_ms)
      read
    }
  }
}

fn media_read() -> memo.Memo(List(String)) {
  memo.new("runtime/media_read", decode.list(decode.string))
}

/// longer than a model can stay out of the catalog.
const media_read_ms = 604_800_000
