//// priced on the original clip. a smaller copy does not change the sizing

import albedo_image/clip
import albedo_model as types
import albedo_model/size
import albedo_process/memo
import gleam/bit_array
import gleam/dynamic/decode
import gleam/option.{None}
import gleam/result

pub fn route(
  endpoint: String,
  model: String,
  limits: types.ImageLimits,
) -> size.Route {
  size.Route(endpoint, model, fn(image) {
    case limits.fidelity.tokens {
      None -> None
      _ ->
        duration_ms(image)
        |> option.from_result
        |> option.then(types.clip_tokens(limits.fidelity, image, _))
    }
  })
}

/// the first sizing of a stored clip reads its whole payload
fn duration_ms(image: types.Image) -> Result(Int, Nil) {
  let key = types.image_identity(image)
  let known = case memo.get(durations(), key) {
    Ok(known) -> known
    Error(Nil) -> {
      let known =
        payload(image)
        |> result.try(bit_array.base64_decode)
        |> result.try(clip.duration_ms)
        |> result.unwrap(unknown)
      memo.put_for(durations(), key, known, remembered)
      known
    }
  }
  case known {
    _ if known == unknown -> Error(Nil)
    _ -> Ok(known)
  }
}

fn payload(image: types.Image) -> Result(String, Nil) {
  case types.image_data(image) {
    types.InlineData(data) -> Ok(data)
    types.StoredData(read:, ..) -> read()
    types.HeldData(_) -> Error(Nil)
  }
}

const unknown = -1

const remembered = 86_400_000

fn durations() -> memo.Memo(Int) {
  memo.new("runtime/clip_durations", decode.int)
}
