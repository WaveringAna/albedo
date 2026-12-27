//// Prometheus is a daemon startup choice. A settings patch changes only the
//// next start; the current result holds no port, bearer or listener handle.

import albedo_env/log
import albedo_file
import albedo_file/info
import albedo_process/pinned
import albedo_process/within
import albedo_sdk/settings_store
import gleam/dict
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Status {
  Off
  Running
  Unconfigured
  InvalidConfig
  BindFailed
}

pub fn name(status: Status) -> String {
  case status {
    Off -> "off"
    Running -> "running"
    Unconfigured -> "unconfigured"
    InvalidConfig -> "invalid_config"
    BindFailed -> "bind_failed"
  }
}

fn outcomes() -> pinned.Pinned(Status) {
  pinned.new("albedo/settings/metrics_settings")
}

pub fn status(home: String) -> Status {
  pinned.get(outcomes(), home) |> result.unwrap(Off)
}

/// Before this preference existed, a valid environment enabled metrics.
/// Preserve that opt-in without saving an implicit choice to picker.json.
pub fn start(
  home: String,
  config: Result(Option(listener), String),
  bind: fn(listener) -> Result(Nil, String),
) -> Nil {
  let outcome = case preference(home), config {
    Error(_), _ -> {
      log.error("metrics disabled: could not read Prometheus preference")
      InvalidConfig
    }
    Ok(Some(False)), _ | Ok(None), Ok(None) -> Off
    _, Error(reason) -> {
      log.error("metrics disabled: " <> reason)
      InvalidConfig
    }
    _, Ok(None) -> Unconfigured
    _, Ok(Some(listener)) ->
      case bind(listener) {
        Ok(Nil) -> Running
        Error(reason) -> {
          log.error("metrics disabled: " <> reason)
          BindFailed
        }
      }
  }
  pinned.put(outcomes(), home, outcome)
}

/// Even a missing picker needs the lock: recovery may publish an opt-out.
/// A stalled settings read must not hold up the required services.
fn preference(home: String) -> Result(Option(Bool), Nil) {
  use saved <- result.try(
    within.run(1500, fn() {
      use <- settings_store.with_lock(home)
      use picker <- result.try(settings_store.load(home, "picker.json"))
      case dict.get(picker, "prometheus") {
        Error(Nil) -> implicit_choice(home)
        Ok(value) ->
          decode.run(value, decode.bool)
          |> result.map(Some)
          |> result.replace_error("invalid Prometheus preference")
      }
    }),
  )
  result.replace_error(saved, Nil)
}

/// The settings store treats ENOENT as an empty document. A broken link also
/// gives ENOENT, but is not evidence that the operator never opted out.
fn implicit_choice(home: String) -> Result(Option(Bool), String) {
  let path = albedo_file.join(home, "picker.json")
  case info.read_link(path), info.read(path) {
    Error(info.Missing), Error(info.Missing) | Ok(_), Ok(_) -> Ok(None)
    _, _ -> Error("unreadable picker.json")
  }
}
