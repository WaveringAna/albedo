//// Offline: what a worker spawn copies. gleam run -m albedo/manual/copy_probe
////
//// Prints the heap words a process spawned over each value carries, so a
//// value that should be shared (installed extensions) shows as nothing and
//// a per-session one (the composition) shows what it actually costs.

import albedo/assembly/composition/composition
import albedo/lifecycle/host_install
import albedo/runtime
import albedo/runtime/copy_support
import albedo/session/session_fixture
import albedo_sdk/extension
import gleam/int
import gleam/io
import gleam/list

@external(erlang, "erlang", "element")
fn element(index: Int, term: a) -> b

fn report(name: String, term: a) -> Nil {
  io.println(
    name
    <> ": "
    <> int.to_string(copy_support.captured_words(term) * 8 / 1024)
    <> " KiB",
  )
}

pub fn main() -> Nil {
  host_install.install()
  let workspace = "/tmp"
  let assert Ok(host) = runtime.start(":memory:")
  session_fixture.initialise(host)
  session_fixture.create(host, "probe", workspace)
  let assert Ok(session) = runtime.open_session(host, "probe", workspace)
  report("empty closure", Nil)
  report("Runtime", host)
  report("installed extensions", runtime.installed(host))
  report("Session", session)
  // Session(id, cwd, kernel, owner, composition, ...): the composition is
  // element 6 of the record tuple, after the constructor tag.
  let composed = element(6, session)
  report("  composition.extensions", composition.extensions(composed))
  // Composition(extensions, static, managed, failures): managed is element 4.
  let managed: List(extension.Prepared) = element(4, composed)
  list.each(managed, fn(prepared) {
    report("  managed " <> prepared.extension, prepared.value)
  })
  report("  instructions", runtime.instructions(runtime.prepared(session)))
  report("  context", runtime.context(runtime.prepared(session)))
  runtime.stop(host)
}
