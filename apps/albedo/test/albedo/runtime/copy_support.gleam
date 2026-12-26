//// How much a process spawned over a value copies into its heap. A value
//// shared through `persistent_term` or a literal copies nothing, so the
//// count stays at the baseline of `captured_words(Nil)`.

import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid}

/// The total heap words of a process whose closure holds `term`, measured
/// while it waits.
pub fn captured_words(term: a) -> Int {
  let ready = process.new_subject()
  let holder =
    process.spawn_unlinked(fn() {
      let go = process.new_subject()
      process.send(ready, go)
      process.receive_forever(go)
      term
    })
  let go = process.receive_forever(ready)
  let words = process_info(holder, atom.create("total_heap_size")).1
  process.send(go, Nil)
  words
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: Atom) -> #(Atom, Int)

/// The heap words `term` occupies, counting a part it holds twice once.
@external(erlang, "erts_debug", "size")
pub fn held_words(term: a) -> Int
