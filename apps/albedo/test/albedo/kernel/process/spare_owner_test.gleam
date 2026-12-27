//// An unused spare kernel ends when it is stopped and when its owner dies.
////
//// A spare is a whole interpreter started ahead of a session's first cell.
//// One whose custodian lets it outlive a stop, or its runtime, leaks a
//// Python process per spare for the life of the machine.

import albedo/kernel/driver
import albedo/kernel/process/spare.{type Spare}
import albedo_property/poll
import gleam/dynamic/decode
import gleam/erlang/charlist
import gleam/erlang/process
import gleam/int
import gleam/string

pub fn a_spare_ends_when_stopped_and_when_its_owner_dies_test() -> Nil {
  let owner = process.spawn_unlinked(fn() { process.sleep_forever() })

  let assert Ok(stopped) = driver.start_spare(owner, ["run"])
  let first = interpreter(stopped)
  assert alive(first)
  assert driver.stop_spare(stopped) == Ok(Nil)
  assert !driver.spare_current(stopped)
  assert ends(first, 500)

  let assert Ok(orphaned) = driver.start_spare(owner, ["run"])
  let second = interpreter(orphaned)
  assert alive(second)
  process.kill(owner)
  assert ends(second, 500)
  assert settles(orphaned, 500)
}

/// Whether the spare's handle stops offering it within `tries` polls: its
/// custodian may still be finishing the cleanup after the interpreter ended.
fn settles(spare: Spare, tries: Int) -> Bool {
  poll.eventually(tries * 10, 10, fn() { !driver.spare_current(spare) })
}

/// The OS pid of the spare's interpreter, from its readiness line.
fn interpreter(spare: Spare) -> Int {
  let assert Ok(pid) = decode.run(spare.fields, decode.at(["pid"], decode.int))
  pid
}

/// Whether `pid` runs. A killed process is a zombie until it is reaped,
/// which `kill -0` still finds.
fn alive(pid: Int) -> Bool {
  case
    os_cmd(charlist.from_string(
      "ps -o stat= -p " <> int.to_string(pid) <> " 2>/dev/null",
    ))
    |> charlist.to_string
    |> string.trim
  {
    "" -> False
    "Z" <> _ -> False
    _ -> True
  }
}

/// Whether `pid` ends within `tries` ten-millisecond polls.
fn ends(pid: Int, tries: Int) -> Bool {
  poll.eventually(tries * 10, 10, fn() { !alive(pid) })
}

@external(erlang, "os", "cmd")
fn os_cmd(command: charlist.Charlist) -> charlist.Charlist
