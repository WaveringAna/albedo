//// The zygote's holder ends it once no fork has been asked for in its idle
//// period, and keeps it while forks keep coming.
////
//// A zygote is a whole interpreter with the spare's imports loaded: one
//// that never ends holds that memory after the wakes stop, and one ended
//// while spares are still forked costs each of them a cold start. E2E
//// waited out a scaled idle minute on a real zygote; here the holder runs
//// over a port to `cat`, which stands in for the zygote and exits when its
//// port closes, with an idle period of a second. That the real
//// zygote exits when its stdin closes is spare_protocol_test's.

import albedo/kernel/process/native
import albedo/kernel/process/spare
import albedo_clock
import albedo_ports/subprocess
import gleam/erlang/process.{type Pid}
import gleam/list
import gleam/option.{Some}

const idle_ms = 1000

fn holder(owner: Pid, idle_ms: Int) -> Pid {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let assert Ok(cat) = subprocess.on_path("cat")
      let assert Ok(port) = native.open(cat, [native.Binary])
      process.send(ready, Nil)
      spare.serve_zygote(owner, port, "/zygote/s", idle_ms)
    })
  let assert Ok(Nil) = process.receive(ready, 5000)
  pid
}

/// When `pid` ended, in monotonic milliseconds, if within ten seconds.
fn ended_at(pid: Pid) -> Result(Int, Nil) {
  let monitor = process.monitor(pid)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) {
    albedo_clock.monotonic_ms()
  })
  |> process.selector_receive(10_000)
}

pub fn forks_keep_the_zygote_and_an_idle_period_without_one_ends_it_test() -> Nil {
  let zygote = holder(process.self(), idle_ms)
  // Forks asked for every tenth of the idle period, for one and a half
  // periods. Each wait leaves nine tenths of the period for a loaded
  // scheduler to overrun before the holder may rightly end the zygote.
  let monitor = process.monitor(zygote)
  let ended =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
  let asking = fn(_ask) {
    assert process.selector_receive(ended, idle_ms / 10) == Error(Nil)
    spare.zygote_path_of(zygote) == Some("/zygote/s")
  }
  let asks = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14]
  assert list.all(asks, asking)
  process.demonitor_process(monitor)
  // The holder restarts its timer before the caller receives its reply.
  let last = albedo_clock.monotonic_ms()
  assert spare.zygote_path_of(zygote) == Some("/zygote/s")
  assert process.is_alive(zygote)
  let assert Ok(ended) = ended_at(zygote)
  // Never before a whole idle period since the last fork.
  assert ended - last >= idle_ms
}

pub fn the_zygote_ends_with_the_runtime_that_started_it_test() -> Nil {
  let owner = process.spawn_unlinked(fn() { process.sleep_forever() })
  // Idle for a minute: only its owner's end can end it now.
  let zygote = holder(owner, 60_000)
  let killed = albedo_clock.monotonic_ms()
  process.kill(owner)
  let assert Ok(ended) = ended_at(zygote)
  assert ended - killed < 5000
}
