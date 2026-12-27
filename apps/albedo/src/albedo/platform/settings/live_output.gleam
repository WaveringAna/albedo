//// How much of a reply's text and thinking reaches watchers while it streams:
//// the daemon-wide default saved in `picker.json` as the `ui` group's
//// `live_output`, which a session's own choice overrides.

import albedo_process/pinned
import albedo_sdk/settings_store
import gleam/dict
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Mode {
  /// Every frame's deltas are published.
  Stream
  /// As `Stream`, but a reply faster than the cap is published about once a
  /// second.
  Capped
  /// No deltas are published; a reply appears when it commits.
  Off
}

/// The mode of a home that never chose one.
pub const default_mode = Capped

pub fn name(mode: Mode) -> String {
  case mode {
    Stream -> "stream"
    Capped -> "capped"
    Off -> "off"
  }
}

fn parse(text: String) -> Result(Mode, Nil) {
  case text {
    "stream" -> Ok(Stream)
    "capped" -> Ok(Capped)
    "off" -> Ok(Off)
    _ -> Error(Nil)
  }
}

/// A saved choice, None for none or one this build does not know.
pub fn chosen(name: Option(String)) -> Option(Mode) {
  option.then(name, fn(name) { parse(name) |> option.from_result })
}

pub fn decoder() -> decode.Decoder(Mode) {
  use text <- decode.then(decode.string)
  case parse(text) {
    Ok(mode) -> decode.success(mode)
    Error(Nil) -> decode.failure(default_mode, "live output mode")
  }
}

/// The session's own mode, or the home's default when it follows that.
pub fn effective(home: String, chosen: Option(Mode)) -> Mode {
  case chosen {
    Some(mode) -> mode
    None -> default(home)
  }
}

fn defaults() -> pinned.Pinned(Mode) {
  pinned.new("albedo/platform/settings/live_output")
}

/// The home's default, read from `picker.json` once and then from memory.
/// An unreadable file or value reads as `default_mode`.
pub fn default(home: String) -> Mode {
  case pinned.get(defaults(), home) {
    Ok(mode) -> mode
    Error(Nil) -> {
      let mode =
        settings_store.load(home, "picker.json")
        |> result.try(fn(picker) {
          dict.get(picker, "live_output") |> result.replace_error("")
        })
        |> result.try(fn(value) {
          decode.run(value, decoder()) |> result.replace_error("")
        })
        |> result.unwrap(default_mode)
      pinned.put(defaults(), home, mode)
      mode
    }
  }
}

/// Records the default a settings patch saved, so sessions follow it from
/// their next delta.
pub fn saved_default(home: String, mode: Mode) -> Nil {
  pinned.put(defaults(), home, mode)
}
