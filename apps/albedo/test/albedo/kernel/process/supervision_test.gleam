//// Process-group termination must clean up descendants and races beyond normal E2E teardown.
//// Kernel-level supervision: owned process groups, quota accounting, verified stops.

import albedo/kernel as python
import albedo/kernel/kernel_fixture
import albedo/kernel/protocol/cell_status
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_sdk/store
import gleam/int
import gleeunit/should

/// A group and the descendant that outlived the command must become
/// absent. Permission errors do not prove termination. Reaping takes a
/// moment, which a loaded host can stretch to seconds, so it waits up to 10 s.
const reaped_probe =
  "import os, time\nstate = 'alive'\nfor _ in range(500):\n"
  <> "    reachable = 0\n"
  <> "    for probe in (lambda: os.killpg(job.group.pgid, 0), lambda: os.kill(grandchild, 0)):\n"
  <> "        try:\n            probe()\n            reachable += 1\n"
  <> "        except ProcessLookupError:\n            pass\n"
  <> "    if reachable == 0:\n        state = 'gone'\n        break\n"
  <> "    time.sleep(0.02)\n"

/// Parent programs for a job, as `program`: each prints the pid of a sleeping
/// child that stays in the job's group, then waits for it or leaves it behind.
const waits_on_a_sleeper =
  "program = 'import subprocess; child = subprocess.Popen([\"sleep\", \"30\"]); print(child.pid, flush=True); child.wait()'\n"

const leaves_a_sleeper =
  "program = 'import subprocess; child = subprocess.Popen([\"sleep\", \"30\"]); print(child.pid, flush=True)'\n"

pub fn deadline_ends_the_group_and_reports_it_test() -> Nil {
  let assert Ok(store) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(kernel) = kernel_fixture.local(store, "/tmp")
  let assert Ok(outcome) =
    python.execute(
      kernel,
      "a",
      waits_on_a_sleeper
        // The deadline must outlast the parent's startup, or the job ends
        // before the grandchild it is meant to take down exists.
        <> "import os, sys\njob = run(sys.executable, '-c', program, timeout=3)\nawait job\n"
        <> "grandchild = int(job.tail().split()[0])\n"
        <> reaped_probe
        <> "(job.timed_out, job.termination.gone, state, job.poll() < 0, "
        <> "'deadline exceeded after 3s' in job.tail(), 'terminated' in job.tail())",
      40_000,
    )
  outcome.status |> should.equal(cell_status.Succeeded)
  outcome.value |> should.equal("(True, True, 'gone', True, True, True)")
  let assert Ok(_) = python.stop(kernel)
  assert store.close(store) == Ok(Nil)
}

pub fn command_exit_ends_a_descendant_that_holds_output_test() -> Nil {
  let assert Ok(store) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(kernel) = kernel_fixture.local(store, "/tmp")
  let assert Ok(outcome) =
    python.execute(
      kernel,
      "a",
      leaves_a_sleeper
        <> "import os, sys, time\nstarted = time.monotonic()\n"
        <> "job = run(sys.executable, '-c', program, timeout=30)\nawait job\n"
        <> "grandchild = int(job.tail().split()[0])\n"
        <> reaped_probe
        <> "(job.timed_out, job.termination.gone, state, time.monotonic() - started < 15)",
      40_000,
    )
  outcome.status |> should.equal(cell_status.Succeeded)
  outcome.value |> should.equal("(False, True, 'gone', True)")
  let assert Ok(_) = python.stop(kernel)
  assert store.close(store) == Ok(Nil)
}

pub fn stop_ends_a_running_job_group_test() -> Nil {
  let assert Ok(store) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(kernel) = kernel_fixture.local(store, "/tmp")
  let assert Ok(started) =
    python.execute(
      kernel,
      "a",
      "import asyncio\nlate = run('sleep', '30', timeout=300)\nwhile late.group is None:\n    await asyncio.sleep(0.05)\nlate.group.pgid",
      30_000,
    )
  let assert Ok(pgid) = int.parse(started.value)
  // The typed stop is the supervisor's verdict: every owned group is gone.
  let assert Ok(_) = python.stop(kernel)
  let assert Ok(probe) = kernel_fixture.local(store, "/tmp")
  let assert Ok(checked) =
    python.execute(
      probe,
      "b",
      "import os\nstate = 'alive'\ntry:\n    os.killpg("
        <> int.to_string(pgid)
        <> ", 0)\nexcept ProcessLookupError:\n    state = 'gone'\nstate",
      30_000,
    )
  checked.value |> should.equal("'gone'")
  let assert Ok(_) = python.stop(probe)
  assert store.close(store) == Ok(Nil)
}
