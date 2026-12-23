//// Which models an OpenAI-compatible endpoint's picker offers from its own
//// /models list. A model that lists its outputs is a chat model when it
//// produces text, whatever its id says; one that lists none is judged by its
//// id. The defect is a picker that offers an image or speech model, or hides
//// a chat model with an audio output.

import albedo_models_dev/endpoint_models
import albedo_openai/catalog
import gleam/bit_array

pub fn the_picker_keeps_the_models_that_produce_text_test() -> Nil {
  let body =
    bit_array.from_string(
      "{\"data\":[{\"id\":\"audio-chat\",\"architecture\":{\"output_modalities\":[\"text\",\"audio\"]}},{\"id\":\"image-only\",\"architecture\":{\"output_modalities\":[\"image\"]}},{\"id\":\"plain-chat\",\"architecture\":{\"output_modalities\":[\"text\"]}},{\"id\":\"legacy-tts\"},{\"id\":\"legacy-chat\"},{\"id\":\"auto\"}]}",
    )
  let produces = catalog.output_modalities(body)
  assert catalog.ids(body, endpoint_models.is_chat_model(_, produces))
    == Ok(["audio-chat", "legacy-chat", "plain-chat"])
}
