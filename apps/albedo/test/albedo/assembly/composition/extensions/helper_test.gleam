//// A helper that outlives its wait must not stay behind with the commands it
//// started. The hooks and verifier waits (660 s and 305 s) are too long for
//// an E2E scenario, so this runs the real verifier helper with a short wait.

import albedo/support/scratch
import albedo_clock
import albedo_property/poll
import albedo_protect
import albedo_sdk/helper
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/charlist
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string

pub fn cancelled_helper_is_killed_with_its_command_test() -> Nil {
  use directory <- with_directory
  // The command records the helper's pid (its parent) and its own, then
  // outlasts the wait; the helper's own timeout is 300 s.
  let request =
    json.object([
      #("cwd", json.string(directory)),
      #(
        "command",
        json.string(
          "echo $PPID $$ > pids.tmp && mv pids.tmp pids && exec sleep 60",
        ),
      ),
    ])
    |> json.to_string
  cancel_when_ready(request, directory <> "/pids")
  let assert Ok(bytes) = read_file(directory <> "/pids")
  let assert Ok(text) = bit_array.to_string(bytes)
  let assert [helper_pid, command_pid] =
    string.split(string.trim(text), " ")
    |> list.map(int.parse)
    |> result.values
  assert gone(helper_pid, 10_000)
  assert gone(command_pid, 10_000)
}

/// Runs `body` in a fresh directory under the test run's TMPDIR, the
/// verifier command's working directory.
fn with_directory(body: fn(String) -> Nil) -> Nil {
  let directory = scratch.directory("helper-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(directory) })
  body(directory)
}

/// True once the process has exited (a zombie counts), polling for up to
/// `wait` milliseconds: a killed process is reaped asynchronously.
fn gone(os_pid: Int, wait: Int) -> Bool {
  poll.eventually(wait, 50, fn() {
    let stat =
      charlist.from_string("ps -o stat= -p " <> int.to_string(os_pid))
      |> os_cmd
      |> charlist.to_string
      |> string.trim
    stat == "" || string.starts_with(stat, "Z")
  })
}

@external(erlang, "os", "cmd")
fn os_cmd(command: charlist.Charlist) -> charlist.Charlist

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

pub fn expired_wait_returns_timeout_test() -> Nil {
  assert helper.run(
      "runtime/process/albedo_verifier.py",
      "verifier",
      "{\"command\":\"sleep 60\"}",
      0,
    )
    == helper.TimedOut
}

/// Runs the verifier helper with `request` in another process, and kills
/// that process once the command has written `ready`.
fn cancel_when_ready(request: String, ready: String) -> Nil {
  let caller =
    process.spawn_unlinked(fn() {
      helper.run(
        "runtime/process/albedo_verifier.py",
        "verifier",
        request,
        300_000,
      )
    })
  let monitor = process.monitor(caller)
  use <- albedo_protect.finally(after: fn() {
    process.kill(caller)
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive_forever
  })
  await_ready(ready, albedo_clock.monotonic_ms() + 10_000)
}

fn await_ready(path: String, deadline: Int) -> Nil {
  case
    poll.eventually_by(deadline, 10, fn() { result.is_ok(read_file(path)) })
  {
    True -> Nil
    False -> panic as "helper did not start the command"
  }
}

pub fn successful_helper_exits_without_watchdog_shutdown_failure_test() -> Nil {
  assert helper.run(
      "runtime/process/albedo_verifier.py",
      "verifier",
      "{\"command\":\"exit 0\"}",
      5000,
    )
    == helper.Exited(0, "")
}

pub fn descendants_are_stopped_after_the_command_leader_exits_test() -> Nil {
  use directory <- with_directory
  let request =
    json.object([
      #("cwd", json.string(directory)),
      #("command", json.string("sleep 60 & echo $! > descendant; exit 0")),
    ])
    |> json.to_string
  assert helper.run(
      "runtime/process/albedo_verifier.py",
      "verifier",
      request,
      5000,
    )
    == helper.Exited(0, "")
  let assert Ok(bytes) = read_file(directory <> "/descendant")
  let assert Ok(text) = bit_array.to_string(bytes)
  let assert Ok(pid) = int.parse(string.trim(text))
  assert gone(pid, 10_000)
}

/// A helper that writes past the cap is reported as overflowed with its
/// status, never as an exit with part of its output; under the cap its
/// whole output is kept.
pub fn output_past_the_cap_overflows_test() -> Nil {
  use #(cap, overflows) <- list.each([#(1000, True), #(1_000_000, False)])
  let request =
    json.object([
      #("command", json.string("head -c 5000 /dev/zero | tr '\\0' a; exit 3")),
    ])
    |> json.to_string
  case
    helper.run_capped(
      "runtime/process/albedo_verifier.py",
      "verifier",
      request,
      30_000,
      cap,
    )
  {
    helper.Overflowed(1) -> {
      assert overflows
    }
    helper.Exited(1, output) -> {
      assert !overflows
      assert string.code_unit_size(output) > 1000
    }
    _ -> panic as "verifier helper did not exit with its failure"
  }
}
