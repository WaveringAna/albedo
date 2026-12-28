import albedo_gemini/request
import albedo_model as types
import gleam/json
import gleam/option.{None, Some}
import gleam/string_tree

// The sampling rate affects the prompt's token count. Both endpoints need
// the same inline data and video metadata even with no text or instruction.
pub fn count_and_generation_send_the_same_sampled_video_test() -> Nil {
  let assert Ok(video) = types.image("video/mp4", "eA==", 0, 0, 1)
  let assert Ok(video) = types.with_fps(video, Some(2.5))
  let model =
    types.Request(
      "gemini",
      Some(""),
      [types.UserImage("", [video])],
      [],
      None,
      types.defaults,
    )
  let contents =
    "\"contents\":[{\"role\":\"user\",\"parts\":[{\"inlineData\":{\"mimeType\":\"video/mp4\",\"data\":\"eA==\"},\"videoMetadata\":{\"fps\":2.5}}]}]"
  let assert Ok(fields) = request.count_fields(model)
  assert json.to_string(json.object(fields)) == "{" <> contents <> "}"
  let assert Ok(body) = request.encode_body(model)
  assert string_tree.to_string(body)
    == "{" <> contents <> ",\"generationConfig\":{}}"
}
