import albedo_ext_run/service
import albedo_sdk/client_api
import albedo_sdk/kernel
import albedo_wire/common
import gleam/dict
import gleam/json
import gleam/option.{None, Some}
import gleam/string
import gleeunit
import gleeunit/should

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn format_running_test() -> Nil {
  let now = 1_700_000_000_000
  service.format_running(0, now) |> should.equal("")
  service.format_running(now - 20_000, now) |> should.equal("<1 min")
  service.format_running(now - 26 * 60_000, now) |> should.equal("26 min")
  service.format_running(now - 60 * 60_000, now) |> should.equal("1 h")
  service.format_running(now - 72 * 60_000, now) |> should.equal("1 h 12 min")
}

pub fn descriptor_includes_elapsed_children_and_quiet_code_test() -> Nil {
  let now = 1_700_000_000_000
  let cell =
    kernel.Job(
      id: "s/call-1",
      pid: None,
      command: "watch remote host",
      service: False,
      kind: "cell",
      parent_id: None,
      started_at: now - 26 * 60_000,
    )
  let child =
    kernel.Job(
      id: "job-1",
      pid: Some(4201),
      command: "sleep 300",
      service: False,
      kind: "command",
      parent_id: Some("s/call-1"),
      started_at: now - 3 * 60_000,
    )
  let assert Ok(actions) = client_api.actions([])
  let quiet =
    dict.from_list([
      #(
        "s/call-1",
        Some("# watch remote host\nimport asyncio\nawait asyncio.sleep(20)"),
      ),
    ])
  let encoded =
    service.descriptor(actions, [cell, child], 1, quiet, now)
    |> common.encode_page_descriptor
    |> json.to_string
  string.contains(encoded, "watch remote host · 26 min") |> should.be_true
  string.contains(encoded, "running 26 min · cell") |> should.be_true
  string.contains(encoded, "sleep 300 · running 3 min") |> should.be_true
  string.contains(encoded, "waiting for output") |> should.be_true
  string.contains(encoded, "await asyncio.sleep(20)") |> should.be_true
}
