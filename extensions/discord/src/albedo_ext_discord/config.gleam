import albedo_sdk/input
import albedo_sdk/settings
import gleam/dynamic/decode

pub const default_debounce = 1500

fn debounce() -> settings.Setting(Int) {
  settings.whole(
    "debounceMs",
    "message debounce (ms)",
    "Wait for follow-up messages before starting a turn. Set to 0 to skip debounce, channel jitter, and typing holds.",
    default_debounce,
    0,
    input.event_hold_max_ms,
  )
}

fn typing() -> settings.Setting(String) {
  settings.text(
    "typing",
    "typing indicator",
    "When the bot shows itself typing: thinking (default, from its model's first output until the turn ends), tool (only while a request writes a tool call), or send (from when a tool call's arguments contain discord.send( until the request is over).",
    "thinking",
  )
}

pub fn section() -> settings.Section(#(Int, String)) {
  settings.section(
    "discord",
    "Discord",
    settings.Tools,
    [settings.field(debounce()), settings.field(typing())],
    {
      use debounce_ms <- settings.value(debounce())
      use typing <- settings.value(typing())
      decode.success(#(debounce_ms, typing))
    },
    fn(config) {
      case config.1 {
        "thinking" | "tool" | "send" -> Ok(config)
        _ -> Error("discord typing must be thinking, tool, or send")
      }
    },
  )
}

pub fn debounce_ms() -> Int {
  case settings.load_section(section()) {
    Ok(#(debounce_ms, _)) -> debounce_ms
    Error(_) -> default_debounce
  }
}

pub fn typing_mode() -> String {
  case settings.load_section(section()) {
    Ok(#(_, typing)) -> typing
    Error(_) -> "thinking"
  }
}
