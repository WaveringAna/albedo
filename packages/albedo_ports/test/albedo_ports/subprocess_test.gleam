//// A subprocess run keeps only what its cap allows, is killed at its
//// deadline, and does not pass a variable outside the allowlist to the
//// command.

import albedo_clock
import albedo_ports
import albedo_ports/subprocess
import albedo_property/poll
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub fn output_past_the_cap_is_dropped_test() -> Nil {
  let assert subprocess.Exited(0, "abc") =
    subprocess.run("/bin/sh", ["-c", "printf abcdef"], None, [], 5000, Some(3))
  let assert subprocess.Exited(3, "in") =
    subprocess.run(
      "/bin/sh",
      ["-c", "head -c 2; exit 3"],
      Some("in"),
      [],
      5000,
      None,
    )
  Nil
}

pub fn a_command_keeps_its_output_whatever_its_status_test() -> Nil {
  let assert #(0, "success") =
    subprocess.execute("sh", ["-c", "printf success"], None, Some(1000))
  let assert #(7, "failure") =
    subprocess.execute("sh", ["-c", "printf failure; exit 7"], None, Some(1000))
  Nil
}

pub fn a_command_past_its_deadline_is_killed_test() -> Nil {
  let assert subprocess.TimedOut =
    subprocess.run("/bin/sh", ["-c", "sleep 30"], None, [], 50, None)
  let assert #(126, "the command timed out") =
    subprocess.execute("sh", ["-c", "sleep 30"], None, Some(50))
  Nil
}

/// A command that never stops writing always has output waiting, and is
/// still killed at its deadline rather than read for as long as it writes.
pub fn a_command_writing_past_its_deadline_is_killed_test() -> Nil {
  let began = albedo_clock.monotonic_ms()
  let assert subprocess.TimedOut =
    subprocess.run("/bin/sh", ["-c", "exec yes"], None, [], 100, Some(16))
  // Far under eunit's five-second limit, which an unbounded read can reach.
  assert albedo_clock.monotonic_ms() - began < 3000
}

pub fn a_variable_outside_the_allowlist_is_removed_test() -> Nil {
  let name = "ALBEDO_PORTS_TEST_SECRET"
  let _ = putenv(charlist.from_string(name), charlist.from_string("hidden"))
  let assert #(0, "") =
    subprocess.execute(
      "sh",
      ["-c", "printf %s \"$" <> name <> "\""],
      None,
      None,
    )
  let assert #(126, _) =
    subprocess.execute("albedo-ports-no-such-program", [], None, None)
  let _ = unsetenv(charlist.from_string(name))
  Nil
}

/// A launch failure from `open_port` (such as EACCES on a non-executable file
/// or ENOENT on a missing binary) returns status 126 rather than raising.
pub fn a_launch_failure_returns_status_126_test() -> Nil {
  let assert #(126, reason) =
    subprocess.execute("./gleam.toml", [], None, Some(500))
  assert reason != ""
  let assert subprocess.Exited(126, missing_reason) =
    subprocess.run("/albedo-ports-no-such-binary", [], None, [], 500, None)
  assert missing_reason != ""
  Nil
}

/// `albedo_ports.kill` still terminates a child opened by absolute path when
/// `PATH` has no `kill` binary, and `kill_pid` rejects non-positive PIDs.
pub fn kill_succeeds_under_restricted_path_test() -> Nil {
  assert albedo_ports.kill_pid(0) == Error(Nil)
  assert albedo_ports.kill_pid(-1) == Error(Nil)
  let assert Ok(sleep_path) = albedo_ports.find_executable("sleep")
  let port =
    albedo_ports.open(sleep_path, [
      albedo_ports.Args(["60"]),
      albedo_ports.ExitStatus,
      albedo_ports.Binary,
      albedo_ports.Hide,
    ])
  let assert Ok(pid) = albedo_ports.os_pid(port)
  let saved_path = read_env("PATH")
  let outcome =
    albedo_protect.rescue(fn() {
      let _ =
        putenv(
          charlist.from_string("PATH"),
          charlist.from_string("/definitely-absent"),
        )
      albedo_ports.kill(port)
    })
  restore_env("PATH", saved_path)
  let assert Ok(Nil) = outcome
  assert poll.eventually(2000, 10, fn() { pid_gone(pid) })
}

fn pid_gone(pid: Int) -> Bool {
  let assert subprocess.Exited(status, _) =
    subprocess.run(
      "/bin/sh",
      ["-c", "kill -0 \"$1\" 2>/dev/null", "sh", int.to_string(pid)],
      None,
      [],
      1000,
      None,
    )
  assert status == 0 || status == 1
  status == 1
}

fn read_env(name: String) -> Result(String, Nil) {
  case decode.run(getenv(charlist.from_string(name)), decode.list(decode.int)) {
    Ok(codepoints) ->
      list.try_map(codepoints, string.utf_codepoint)
      |> result.map(string.from_utf_codepoints)
    Error(_) -> Error(Nil)
  }
}

fn restore_env(name: String, saved: Result(String, Nil)) -> Nil {
  let key = charlist.from_string(name)
  case saved {
    Ok(value) -> {
      let _ = putenv(key, charlist.from_string(value))
      Nil
    }
    Error(Nil) -> {
      let _ = unsetenv(key)
      Nil
    }
  }
}

@external(erlang, "os", "getenv")
fn getenv(name: Charlist) -> Dynamic

@external(erlang, "os", "putenv")
fn putenv(name: Charlist, value: Charlist) -> Bool

@external(erlang, "os", "unsetenv")
fn unsetenv(name: Charlist) -> Bool
