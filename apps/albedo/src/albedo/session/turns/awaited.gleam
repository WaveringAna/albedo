//// Whether work that will wake a session is under way, which the cache
//// warmer asks before each ping (extensions/warm/README.md): a job of its
//// own, or an open child of it, or one beneath it, with work that ends in a
//// report: a turn, or a job its idle session waits on. A child between
//// turns waiting on its build is still working for its parent.
////
//// The session supplies what it reads from the family store, the bus and
//// the runtime, so the walk is checked without them.

import gleam/list

/// What the walk reads about a session's family.
pub type Family {
  Family(
    /// The children of a session, each with whether it is closed. An
    /// unreadable family reads as none.
    children: fn(String) -> List(#(String, Bool)),
    /// Whether the session is in a turn.
    running: fn(String) -> Bool,
    /// Whether the session's kernel runs a job that will wake it.
    awaiting_jobs: fn(String) -> Bool,
  )
}

/// Whether an open child of `id`, or one beneath it through open children,
/// is in a turn or waits on a job.
pub fn children_working(family: Family, id: String) -> Bool {
  list.any(family.children(id), fn(child) {
    let #(child, closed) = child
    !closed
    && {
      family.running(child)
      || family.awaiting_jobs(child)
      || children_working(family, child)
    }
  })
}
