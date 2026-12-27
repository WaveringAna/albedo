//// A kernel or its owner going away must still end every process the kernel
//// started, races beyond normal E2E teardown. Split from supervision_test so
//// the two run side by side.

import albedo/kernel as python
import albedo/kernel/kernel_fixture
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_bytes/ids
import albedo_file
import albedo_property/poll
import albedo_protect
import albedo_sdk/store
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleeunit/should

/// Cells may not spawn processes themselves, but a library they call may:
/// this defines one, `spawn`, compiled outside any cell.
const library_spawn =
  "library = {}\nexec(compile('import subprocess\\ndef spawn(*args, **kwargs):\\n    return subprocess.Popen(*args, **kwargs)', 'fixture_library.py', 'exec'), library)\nspawn = library['spawn']\n"

pub fn owner_death_still_ends_reported_job_groups_test() -> Nil {
  let assert Ok(store) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(kernel) = kernel_fixture.local(store, "/tmp")
  let assert Ok(started) =
    python.execute(
      kernel,
      "a",
      "late = run('sleep', '30', timeout=300)\nimport asyncio\nwhile late.group is None:\n    await asyncio.sleep(0.05)\nlate.group.pgid",
      30_000,
    )
  let assert Ok(pgid) = int.parse(started.value)
  // Kill the kernel from inside a cell: no cleanup callback can run, so the
  // supervisor's own record of the job group is the only remaining owner.
  let assert Error(python.Lost) =
    python.execute(
      kernel,
      "b",
      "import os, signal\nos.kill(os.getpid(), signal.SIGKILL)",
      30_000,
    )
  let assert Ok(probe) = kernel_fixture.local(store, "/tmp")
  let assert Ok(checked) =
    python.execute(
      probe,
      "c",
      "import os\nstate = 'alive'\ntry:\n    os.killpg("
        <> int.to_string(pgid)
        <> ", 0)\nexcept ProcessLookupError:\n    state = 'gone'\nstate",
      30_000,
    )
  checked.value |> should.equal("'gone'")
  let assert Ok(_) = python.stop(probe)
  assert store.close(store) == Ok(Nil)
}

pub fn kernel_death_ends_unregistered_children_in_its_own_group_test() -> Nil {
  let assert Ok(store) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(kernel) = kernel_fixture.local(store, "/tmp")
  let assert Ok(started) =
    python.execute(kernel, "start", library_spawn <> "import subprocess
child = spawn(['sleep', '30'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
child.pid", 30_000)
  let assert Ok(pid) = int.parse(started.value)
  let assert Error(python.Lost) =
    python.execute(
      kernel,
      "die",
      "import os, signal
os.kill(os.getpid(), signal.SIGKILL)",
      30_000,
    )
  let assert Ok(probe) = kernel_fixture.local(store, "/tmp")
  let assert Ok(checked) = python.execute(probe, "check", "import os
state = 'alive'
try:
    os.kill(" <> int.to_string(pid) <> ", 0)
except ProcessLookupError:
    state = 'gone'
state", 30_000)
  checked.value |> should.equal("'gone'")
  let assert Ok(_) = python.stop(probe)
  assert store.close(store) == Ok(Nil)
}

pub fn shutdown_keeps_ownership_of_late_job_registrations_test() -> Nil {
  let assert Ok(store) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(kernel) = kernel_fixture.local(store, "/tmp")
  let assert Ok(path) =
    python.execute(
      kernel,
      "start",
      library_spawn <> "import albedo_cells as kernel, os, subprocess, tempfile
from pathlib import Path
fd, report = tempfile.mkstemp(prefix='albedo-owned-shutdown-')
os.close(fd)
def late():
    child = spawn(['sleep', '30'], start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    Path(report).write_text(str(child.pid))
    kernel.send({'type': 'job_start', 'id': 'late-fixture', 'pgid': child.pid})
    os._exit(0)
kernel.CLEANUP.append(late)
report",
      30_000,
    )
  let assert Ok(_) = python.stop(kernel)
  let assert Ok(probe) = kernel_fixture.local(store, "/tmp")
  let assert Ok(checked) = python.execute(probe, "check", "import os
from pathlib import Path
report = Path(" <> path.value <> ")
pid = int(report.read_text())
report.unlink()
state = 'alive'
try:
    os.kill(pid, 0)
except ProcessLookupError:
    state = 'gone'
state", 30_000)
  checked.value |> should.equal("'gone'")
  let assert Ok(_) = python.stop(probe)
  assert store.close(store) == Ok(Nil)
}

pub fn owner_loss_terminates_a_kernel_held_in_native_code_test() -> Nil {
  let assert Ok(store) = store_fixture.start(":memory:", core_store.tables())
  // Leaving this block closes the owning store, the owner loss under test,
  // once the cell is inside native code. A failed step still closes it.
  let #(pid, reply) = {
    use <- with_cleanup(fn() {
      assert store.close(store) == Ok(Nil)
    })
    use marker <- with_marker
    let assert Ok(kernel) = kernel_fixture.local(store, "/tmp")
    let assert Ok(started) =
      python.execute(
        kernel,
        "pid",
        "import os
os.getpid()",
        30_000,
      )
    let assert Ok(pid) = int.parse(started.value)
    let reply = process.new_subject()
    let _ =
      process.spawn_unlinked(fn() {
        process.send(reply, python.execute(kernel, "native", "import ctypes
from pathlib import Path
native_sleep = ctypes.PyDLL(None).sleep
Path('" <> marker <> "').write_text('entered')
native_sleep(30)", 60_000))
      })
    await_marker(marker, 30_000) |> should.be_true
    #(pid, reply)
  }
  process.receive(reply, 30_000) |> should.equal(Ok(Error(python.Lost)))
  let assert Ok(other) = store_fixture.start(":memory:", core_store.tables())
  use <- with_cleanup(fn() {
    assert store.close(other) == Ok(Nil)
  })
  let assert Ok(probe) = kernel_fixture.local(other, "/tmp")
  let assert Ok(checked) = python.execute(probe, "check", "import os
state = 'alive'
try:
    os.kill(" <> int.to_string(pid) <> ", 0)
except ProcessLookupError:
    state = 'gone'
state", 30_000)
  checked.value |> should.equal("'gone'")
  let assert Ok(_) = python.stop(probe)
  Nil
}

/// The owner's loss still asks an idle kernel to shut down, so its cleanup
/// callbacks run instead of a signal ending it after the shutdown grace.
pub fn owner_loss_runs_the_kernels_cleanup_callbacks_test() -> Nil {
  let assert Ok(store) = store_fixture.start(":memory:", core_store.tables())
  use marker <- with_marker
  {
    use <- with_cleanup(fn() {
      assert store.close(store) == Ok(Nil)
    })
    let assert Ok(kernel) = kernel_fixture.local(store, "/tmp")
    let assert Ok(_) =
      python.execute(kernel, "register", "import albedo_cells as kernel
from pathlib import Path
kernel.CLEANUP.append(lambda: Path('" <> marker <> "').write_text('entered'))", 30_000)
    Nil
  }
  await_marker(marker, 10_000) |> should.be_true
}

// Cleanup must run even when readiness or an assertion fails.
fn with_cleanup(cleanup: fn() -> Nil, body: fn() -> a) -> a {
  albedo_protect.finally(run: body, after: cleanup)
}

/// Runs `body` with the path of a marker file the kernel may write, in a new
/// directory under `/tmp` that is removed afterwards.
fn with_marker(body: fn(String) -> a) -> a {
  let directory = "/tmp/albedo-native-entry-" <> ids.random_hex(16)
  assert make_dir(directory) == atom.to_dynamic(atom.create("ok"))
  let path = directory <> "/entered"
  albedo_protect.finally(run: fn() { body(path) }, after: fn() {
    albedo_file.delete(path)
    let _ = del_dir(directory)
  })
}

/// Whether the marker reads `entered` within `timeout_ms`, checked every
/// 10 ms.
fn await_marker(path: String, timeout_ms: Int) -> Bool {
  poll.eventually(timeout_ms, 10, fn() {
    albedo_file.read(path) == Ok(<<"entered">>)
  })
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir")
fn del_dir(path: String) -> Dynamic
