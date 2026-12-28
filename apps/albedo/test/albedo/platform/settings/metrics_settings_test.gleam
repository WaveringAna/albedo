//// The picker and startup snapshot can disagree until restart. Exercise the
//// real lock, publication and validators with no daemon, credentials or sockets.

import albedo/platform/settings/metrics_settings
import albedo/platform/settings/settings
import albedo/support/scratch
import albedo_sdk/key_environment
import albedo_wire/settings as wire
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}

const on = "{\"prometheus\":true}"

const off = "{\"prometheus\":false}"

fn no_bind(_: Nil) -> Result(Nil, String) {
  panic as "metrics listener should not start"
}

fn read(home: String) -> #(Bool, String, String) {
  let assert Ok(settings.GroupSnapshot(value, Some(tag))) =
    settings.observe_group(home, Some(settings.UI), [], None, fn(_) { True })
  let assert Ok(ui) = decode.run(value, wire.ui_settings_decoder())
  let assert Some(requested) = ui.prometheus
  let assert Some(status) = ui.prometheus_status
  #(requested, wire.ui_settings_prometheus_status_to_string(status), tag)
}

fn patch(
  home: String,
  tag: String,
  body: String,
) -> Result(settings.Publication, settings.Refusal) {
  let assert Ok(value) = json.parse(body, decode.dynamic)
  settings.patch_group(
    home,
    settings.UI,
    tag,
    value,
    [],
    [],
    fn(_) { Ok(dict.new()) },
    fn(current, _) { Ok(current) },
    fn(_, publish) { publish() },
    [],
    None,
    key_environment.empty(),
    fn(_) { True },
  )
}

pub fn operator_opt_in_survives_until_a_client_opts_out_test() -> Nil {
  let home = scratch.directory("albedo-metrics-")
  // An older client's patch must not save the implicit off value.
  let assert #(False, "off", initial) = read(home)
  let assert Ok(_) = patch(home, initial, "{\"thinking\":true}")
  let configured = Ok(Some(Nil))
  metrics_settings.start(home, configured, fn(_) { Error("occupied") })
  let assert #(True, "bind_failed", _) = read(home)
  metrics_settings.start(home, configured, fn(_) { Ok(Nil) })
  let assert #(True, "running", tag) = read(home)
  let assert Ok(response) = patch(home, tag, off)
  let assert #(False, "running", fresh) = read(home)
  let assert settings.UIResource(resource) = response.resource
  assert resource.etag == fresh
  assert resource.value.prometheus == Some(False)
  assert resource.value.prometheus_status
    == Some(wire.UISettingsPrometheusStatusRunning)
  let assert Error(#(412, "precondition_failed", _)) = patch(home, tag, on)
  assert read(home) == #(False, "running", fresh)
  assert json.parse(
      scratch.read(home, "picker.json"),
      decode.dict(decode.string, decode.bool),
    )
    == Ok(dict.from_list([#("thinking", True), #("prometheus", False)]))
  metrics_settings.start(home, configured, no_bind)
  let assert #(False, "off", restarted) = read(home)
  assert restarted != fresh
  scratch.cleanup(home)
}

pub fn enabling_needs_both_restart_and_operator_configuration_test() -> Nil {
  let home = scratch.directory("albedo-metrics-")
  metrics_settings.start(home, Ok(None), no_bind)
  let assert #(False, "off", tag) = read(home)
  let assert Error(#(400, "invalid_request", _)) =
    patch(home, tag, "{\"prometheus\":null}")
  let assert Error(#(400, "invalid_request", _)) =
    patch(home, tag, "{\"prometheus_status\":true}")
  let assert Ok(_) = patch(home, tag, on)
  let assert #(True, "off", _) = read(home)
  metrics_settings.start(home, Ok(None), no_bind)
  let assert #(True, "unconfigured", _) = read(home)
  metrics_settings.start(home, Error("invalid pair"), no_bind)
  let assert #(True, "invalid_config", _) = read(home)
  metrics_settings.start(home, Ok(Some(Nil)), fn(_) { Ok(Nil) })
  let assert #(True, "running", _) = read(home)
  scratch.cleanup(home)
}

pub fn malformed_saved_switch_keeps_notices_readable_and_is_repairable_test() -> Nil {
  let home = scratch.directory("albedo-metrics-")
  let configured = Ok(Some(Nil))
  metrics_settings.start(home, configured, fn(_) { Ok(Nil) })
  let broken = "{\"prometheus\":\"true\",\"dismissed_notices\":[\"seen\"]}"
  let _ = scratch.write(home, "picker.json", broken)
  let assert #(False, "running", stale) = read(home)

  metrics_settings.start(home, configured, no_bind)
  let assert #(False, "invalid_config", fresh) = read(home)
  let assert Ok(settings.GroupSnapshot(all, None)) =
    settings.observe_group(home, None, [], None, fn(_) { True })
  let assert Ok(snapshot) = decode.run(all, wire.settings_decoder())
  assert snapshot.group_resources.ui.etag == fresh
  assert snapshot.ui.dismissed_notices == ["seen"]
  let assert Error(#(412, "precondition_failed", _)) = patch(home, stale, on)
  let assert Error(#(400, "invalid_request", _)) =
    patch(home, fresh, "{\"prometheus\":\"true\"}")
  assert scratch.read(home, "picker.json") == broken

  // Saving false repairs the file and advances the revision even though
  // neither the displayed choice nor the startup status changes.
  let assert Ok(_) = patch(home, fresh, off)
  let assert #(False, "invalid_config", repaired) = read(home)
  assert repaired != fresh
  let saved = scratch.read(home, "picker.json")
  assert json.parse(saved, decode.at(["prometheus"], decode.bool)) == Ok(False)
  assert json.parse(
      saved,
      decode.at(["dismissed_notices"], decode.list(decode.string)),
    )
    == Ok(["seen"])
  metrics_settings.start(home, configured, no_bind)
  let assert #(False, "off", _) = read(home)
  scratch.cleanup(home)
}

pub fn unreadable_preferences_never_fall_back_to_operator_opt_in_test() -> Nil {
  let home = scratch.directory("albedo-metrics-")
  let configured = Ok(Some(Nil))
  let _ = scratch.write(home, "picker.json", "{\"prometheus\":null}")
  metrics_settings.start(home, configured, no_bind)
  let assert #(False, "invalid_config", _) = read(home)
  let _ = scratch.write(home, "picker.json", "{")
  metrics_settings.start(home, configured, no_bind)
  scratch.replace_with_symlink(home, "missing", "picker.json")
  metrics_settings.start(home, configured, no_bind)
  scratch.cleanup(home)

  // An incomplete recovery on a home with no picker yet must not count as
  // a successful read of a missing preference.
  let home = scratch.directory("albedo-metrics-")
  let _ = scratch.write(home, ".settings-recovery", "broken")
  metrics_settings.start(home, configured, no_bind)
  assert metrics_settings.status(home) == metrics_settings.InvalidConfig
  scratch.cleanup(home)
}
