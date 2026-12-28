//// The reasoning efforts and input modalities a compatible endpoint's /models
//// rows advertise. Models without the fields are left out so absent metadata
//// never reads as text-only or crashes decoding.

import albedo_openai/catalog
import gleam/bit_array

pub fn efforts_parse_rows_that_name_them_and_skip_the_rest_test() -> Nil {
  let body =
    bit_array.from_string(
      "{\"data\":[{\"id\":\"claude/claude-opus-5-5\",\"efforts\":[\"low\",\"medium\",\"high\",\"xhigh\",\"max\"]},{\"id\":\"gpt-4o\"},{\"id\":\"mixed\",\"efforts\":[\"low\",7,\"medium\"]}]}",
    )
  assert catalog.efforts(body)
    == [
      #("claude/claude-opus-5-5", ["low", "medium", "high", "xhigh", "max"]),
      #("mixed", ["low", "medium"]),
    ]
}

pub fn input_modalities_reads_architecture_and_lemonade_vision_labels_test() -> Nil {
  let body =
    bit_array.from_string(
      "{\"data\":[{\"id\":\"gufo\",\"architecture\":{\"input_modalities\":[\"text\",\"image\"]}},{\"id\":\"arch-wins\",\"architecture\":{\"input_modalities\":[\"text\"]},\"labels\":[\"vision\"]},{\"id\":\"lemonade-vision\",\"labels\":[\"chat\",\"reasoning\",\"vision\",\"tool-calling\"]},{\"id\":\"mixed-labels\",\"labels\":[\"chat\",42,\"VISION\"]},{\"id\":\"lemonade-text\",\"labels\":[\"chat\",\"reasoning\"]},{\"id\":\"openwebui-default-card\",\"info\":{\"meta\":{\"capabilities\":{\"vision\":true}}}}]}",
    )
  assert catalog.input_modalities(body)
    == [
      #("gufo", ["text", "image"]),
      #("arch-wins", ["text"]),
      #("lemonade-vision", ["text", "image"]),
      #("mixed-labels", ["text", "image"]),
    ]
}
