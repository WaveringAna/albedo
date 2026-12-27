//// A stand-in records starts and EOF without starting Python or a relay.

import albedo/lifecycle/mesh
import albedo/platform/host/optional_service
import albedo/support/scratch
import albedo_file
import albedo_ports
import albedo_property/poll
import albedo_protect
import gleam/erlang/process

const wait_ms = 5000

pub fn enable_crash_disable_and_daemon_exit_test() -> Nil {
  let home = scratch.directory("albedo-mesh-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  let flag = albedo_file.join(home, "mesh/enabled")
  let log = albedo_file.join(home, "events")
  let started = process.new_subject()
  let spawn = fn() {
    process.send(started, Nil)
    // The first helper exits on its own. Later ones wait for stdin EOF.
    albedo_ports.start("/bin/sh", [
      albedo_ports.Cd(home),
      albedo_ports.Args([
        "-c",
        "if test ! -f events; then printf crash > events; exit 1; fi
         printf +start >> events
         read -r line || printf +eof >> events",
      ]),
      albedo_ports.ExitStatus,
      albedo_ports.UseStdio,
    ])
  }
  let owner = process.new_subject()
  process.spawn(fn() {
    let stop = process.new_subject()
    optional_service.supervise(
      "mesh",
      fn() { mesh.start(home, spawn, 20) },
      fn() { Nil },
    )
    process.send(owner, stop)
    process.receive_forever(stop)
  })
  let assert Ok(stop) = process.receive(owner, wait_ms)
  use <- albedo_protect.finally(after: fn() { process.send(stop, Nil) })
  assert process.receive(started, 100) == Error(Nil)
  albedo_file.ensure_parent(flag)
  assert albedo_file.write_private(flag, <<"{}">>) == Ok(Nil)
  expect(log, "crash+start")
  assert process.receive(started, wait_ms) == Ok(Nil)
  assert process.receive(started, wait_ms) == Ok(Nil)
  assert albedo_file.write_private(flag, <<"{\"name\":\"other\"}">>) == Ok(Nil)
  assert process.receive(started, 100) == Error(Nil)
  albedo_file.delete(flag)
  expect(log, "crash+start+eof")
  assert albedo_file.write_private(flag, <<"{}">>) == Ok(Nil)
  expect(log, "crash+start+eof+start")
  process.send(stop, Nil)
  expect(log, "crash+start+eof+start+eof")
}

fn expect(log: String, events: String) -> Nil {
  assert poll.eventually(wait_ms, 10, fn() {
    albedo_file.read(log) == Ok(<<events:utf8>>)
  })
}
