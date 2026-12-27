//// Whether a session awaits work, which the cache warmer asks before each
//// ping (extensions/warm/README.md, `session/awaited`, `kernel.awaits_jobs`).
////
//// The contract: a session awaits work while its kernel runs a job that
//// will wake it (any listed job that is not a service and not a cell, or a
//// remote job its kernel counted but could not list), or while an open
//// child, or one beneath it through open children, is in a turn or awaits a
//// job of its own.
////
//// Defects: a service or a cell kept warm; a remote job the kernel only
//// counted let go cold; a parent let go cold while its child, or a
//// grandchild, sits between turns on a build; a closed child, or what runs
//// beneath it, kept warm. The end-to-end warm suite reached each of these
//// through real kernels, one boot per case; here generated observations and
//// families of up to eight sessions are checked against oracles that walk
//// up from each busy session instead of down from the asking one.

import albedo/kernel
import albedo/session/turns/awaited
import albedo_property
import albedo_sdk/kernel as sdk_kernel
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import qcheck.{type Generator}

fn job() -> Generator(sdk_kernel.Job) {
  use #(service, kind, id) <- qcheck.map(qcheck.tuple3(
    qcheck.bool(),
    qcheck.from_generators(qcheck.return("run"), [
      qcheck.return("cell"),
      qcheck.return("remote"),
    ]),
    qcheck.bounded_int(0, 9),
  ))
  sdk_kernel.Job(
    "job-" <> int.to_string(id),
    Some(100 + id),
    "make",
    service,
    kind,
    None,
    0,
  )
}

fn observation() -> Generator(kernel.Observation) {
  use #(jobs, remote, busy) <- qcheck.map(qcheck.tuple3(
    qcheck.generic_list(job(), qcheck.bounded_int(0, 3)),
    qcheck.bounded_int(0, 2),
    qcheck.bool(),
  ))
  kernel.Observation(
    instance_id: "k",
    build: None,
    linked: True,
    stale: None,
    live_job_count: list.length(jobs) + remote,
    job_ids: list.map(jobs, fn(job) { job.id }),
    running_jobs: jobs,
    awaited_remote_jobs: remote,
    busy:,
  )
}

pub fn a_kernel_awaits_its_waking_jobs_and_its_counted_remote_ones_test() -> Nil {
  use observed <- albedo_property.run(300, observation())
  let waking =
    list.filter(observed.running_jobs, fn(job) {
      case job.service, job.kind {
        True, _ -> False
        False, "cell" -> False
        False, _ -> True
      }
    })
  assert kernel.awaited_jobs(observed) == waking
  assert kernel.awaits_jobs(observed)
    == { waking != [] || observed.awaited_remote_jobs > 0 }
}

type Activity {
  Quiet
  InTurn
  OnJob
}

/// A session of the generated family: its parent (an earlier session, so
/// there are no cycles), whether it is closed, and what it is doing.
type Member {
  Member(parent: Option(Int), closed: Bool, activity: Activity)
}

fn member(index: Int) -> Generator(Member) {
  let parent = case index {
    0 -> qcheck.return(None)
    _ ->
      qcheck.from_weighted_generators(
        #(4, qcheck.map(qcheck.bounded_int(0, index - 1), Some)),
        [#(1, qcheck.return(None))],
      )
  }
  use #(parent, closed, activity) <- qcheck.map(qcheck.tuple3(
    parent,
    qcheck.from_weighted_generators(#(1, qcheck.return(True)), [
      #(3, qcheck.return(False)),
    ]),
    qcheck.from_weighted_generators(#(3, qcheck.return(Quiet)), [
      #(1, qcheck.return(InTurn)),
      #(1, qcheck.return(OnJob)),
    ]),
  ))
  Member(parent, closed, activity)
}

fn family() -> Generator(Dict(Int, Member)) {
  use size <- qcheck.bind(qcheck.bounded_int(1, 8))
  int.range(from: 0, to: size, with: [], run: fn(indexes, index) {
    [index, ..indexes]
  })
  |> list.reverse
  |> list.fold(qcheck.return([]), fn(drawn, index) {
    qcheck.map2(drawn, member(index), fn(members, member) {
      [#(index, member), ..members]
    })
  })
  |> qcheck.map(dict.from_list)
}

pub fn a_parent_awaits_what_runs_beneath_it_through_open_children_test() -> Nil {
  use members <- albedo_property.run(400, family())
  let name = fn(index) { "s" <> int.to_string(index) }
  let walk = walk_family(members, name)
  dict.each(members, fn(asking, _) {
    // Some busy, open session has `asking` as an ancestor, and every
    // session on the way up to it, the busy one included, is open.
    let expected =
      dict.to_list(members)
      |> list.any(fn(entry) {
        let #(busy, member) = entry
        member.activity != Quiet && open_path_to(members, busy, asking)
      })
    assert awaited.children_working(walk, name(asking)) == expected
  })
}

fn walk_family(
  members: Dict(Int, Member),
  name: fn(Int) -> String,
) -> awaited.Family {
  let index_of = fn(id: String) {
    let assert Ok(index) = int.parse(id |> drop_prefix)
    index
  }
  let get = fn(index) {
    let assert Ok(member) = dict.get(members, index)
    member
  }

  awaited.Family(
    children: fn(id) {
      let parent = index_of(id)
      dict.to_list(members)
      |> list.filter(fn(entry) { { entry.1 }.parent == Some(parent) })
      |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
      |> list.map(fn(entry) { #(name(entry.0), { entry.1 }.closed) })
    },
    running: fn(id) { get(index_of(id)).activity == InTurn },
    awaiting_jobs: fn(id) { get(index_of(id)).activity == OnJob },
  )
}

/// Whether `from` lies strictly beneath `ancestor`, with `from` and every
/// session between them open.
fn open_path_to(members: Dict(Int, Member), from: Int, ancestor: Int) -> Bool {
  let assert Ok(member) = dict.get(members, from)
  case member.closed, member.parent {
    True, _ -> False
    False, None -> False
    False, Some(parent) if parent == ancestor -> True
    False, Some(parent) -> open_path_to(members, parent, ancestor)
  }
}

fn drop_prefix(id: String) -> String {
  case id {
    "s" <> rest -> rest
    _ -> id
  }
}
