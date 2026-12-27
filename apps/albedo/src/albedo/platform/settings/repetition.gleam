//// The `repetition` section of extensions.json: when a model is told it seems
//// to repeat its steps (`model_loop/repetition`), and when text written over
//// and over stops a reply (`model_loop/runaway`).

import albedo_sdk/settings
import gleam/dynamic/decode

pub type Settings {
  Settings(steps: settings.Limit, similarity: Int, text: settings.Limit)
}

/// The saved settings, or the defaults when they cannot be read.
pub fn load() -> Settings {
  case settings.load_section(section()) {
    Ok(found) -> found
    Error(_) ->
      Settings(
        settings.Limited(default_steps),
        default_similarity,
        settings.Limited(default_text),
      )
  }
}

/// How many bytes of repeated text stop a stream (`runaway.looping`).
pub fn text_limit() -> settings.Limit {
  load().text
}

const default_steps = 8

const default_similarity = 80

const default_text = 2048

fn steps_setting() -> settings.Setting(settings.Limit) {
  settings.limit(
    "steps",
    "repeating steps",
    "How many consecutive steps of a turn that call the same bindings with nearly the same code tell the model it may be repeating itself. -1 never tells it.",
    settings.Limited(default_steps),
    2,
    1000,
  )
}

fn similarity_setting() -> settings.Setting(Int) {
  settings.whole(
    "similarity",
    "code similarity",
    "How alike, in percent, one step's code must be to the step before it to count as a repeat (difflib's ratio).",
    default_similarity,
    1,
    100,
  )
}

fn text_setting() -> settings.Setting(settings.Limit) {
  settings.limit(
    "text",
    "repeating text",
    "How many bytes of one short text written over and over stop a reply, which then goes on from there. -1 never stops it.",
    settings.Limited(default_text),
    256,
    1_000_000,
  )
}

/// The `repetition` section, which the daemon declares itself.
pub fn section() -> settings.Section(Settings) {
  settings.section(
    "repetition",
    "repeating steps",
    settings.Agents,
    [
      settings.field(steps_setting()),
      settings.field(similarity_setting()),
      settings.field(text_setting()),
    ],
    {
      use steps <- settings.value(steps_setting())
      use similarity <- settings.value(similarity_setting())
      use text <- settings.value(text_setting())
      decode.success(Settings(steps, similarity, text))
    },
    Ok,
  )
}
