//// Which idle kernels the reaper releases, against a reference written from
//// its contract (reaper.gleam): a kernel that runs, holds a live job, or was
//// attached within the grace (the shorter of the detachment grace and the
//// idle limit) is never released; every other one idle past the limit is;
//// and while the pool is still over budget after those, the releasable ones
//// unattended longest go next, as few as bring it under budget. The order is
//// the expired ones, then the trimmed ones, each unattended longest first,
//// with ties in the order the caller listed them.
////
//// Memory pressure depends on nondeterministic RSS in e2e, so the policy is
//// checked here over small pools whose sizes and idle times sit on the
//// limits' boundaries and repeat.

import albedo/kernel/process/reaper.{
  type Candidate, type Limits, Candidate, Limits,
}
import albedo/lifecycle/server
import albedo_property
import gleam/int
import gleam/list
import gleam/order
import qcheck

pub fn the_default_kernel_budget_leaves_room_for_other_kernels_test() -> Nil {
  assert server.default_budget_mb(512) == 256
  assert server.default_budget_mb(2048) == 512
  assert server.default_budget_mb(16_384) == 1024
}

fn candidate(pid: Int) -> qcheck.Generator(Candidate) {
  let idle =
    qcheck.from_generators(qcheck.return(0), [
      qcheck.return(10_000),
      qcheck.return(29_999),
      qcheck.return(30_000),
      qcheck.return(31_000),
      qcheck.return(59_999),
      qcheck.return(60_000),
      qcheck.return(90_000),
    ])
  let kilobytes =
    qcheck.from_generators(qcheck.return(0), [
      qcheck.return(1),
      qcheck.return(600),
      qcheck.return(1000),
    ])
  let running =
    qcheck.from_weighted_generators(#(4, qcheck.return(False)), [
      #(1, qcheck.return(True)),
    ])
  let jobs =
    qcheck.from_weighted_generators(#(4, qcheck.return(0)), [
      #(1, qcheck.return(1)),
    ])
  qcheck.map4(idle, running, jobs, kilobytes, fn(idle, running, jobs, kb) {
    Candidate(pid, idle, running, jobs, kb)
  })
}

fn pool() -> qcheck.Generator(#(List(Candidate), Limits)) {
  let limits =
    qcheck.map3(
      qcheck.from_generators(qcheck.return(30_000), [qcheck.return(60_000)]),
      qcheck.from_generators(qcheck.return(0), [
        qcheck.return(1000),
        qcheck.return(1200),
      ]),
      qcheck.from_generators(qcheck.return(30_000), [qcheck.return(90_000)]),
      Limits,
    )
  use size <- qcheck.bind(qcheck.bounded_int(0, 6))
  use candidates <- qcheck.bind(
    list.repeat(Nil, size)
    |> list.index_map(fn(_, index) { index + 1 })
    |> list.map(candidate)
    |> list.fold(qcheck.return([]), fn(acc, one) {
      qcheck.map2(acc, one, fn(list, one) { list.append(list, [one]) })
    }),
  )
  qcheck.map(limits, fn(limits) { #(candidates, limits) })
}

fn total(candidates: List(Candidate)) -> Int {
  list.fold(candidates, 0, fn(sum, one) { sum + one.kilobytes })
}

/// Unattended longest first, ties in listed order.
fn longest_first(candidates: List(Candidate)) -> List(Candidate) {
  list.index_map(candidates, fn(one, index) { #(index, one) })
  |> list.sort(fn(a, b) {
    case int.compare({ b.1 }.idle_ms, { a.1 }.idle_ms) {
      order.Eq -> int.compare(a.0, b.0)
      other -> other
    }
  })
  |> list.map(fn(pair) { pair.1 })
}

/// The release order the contract asks for, found by trying every prefix of
/// the resident kernels for the shortest one that meets the budget.
fn expected(candidates: List(Candidate), limits: Limits) -> List(Candidate) {
  let grace = int.min(limits.detached_ms, limits.idle_ms)
  let releasable =
    list.filter(candidates, fn(one) {
      !one.running && one.jobs == 0 && one.idle_ms >= grace
    })
    |> longest_first
  let expired =
    list.filter(releasable, fn(one) { one.idle_ms >= limits.idle_ms })
  let resident =
    list.filter(releasable, fn(one) { one.idle_ms < limits.idle_ms })
  let held = total(candidates) - total(expired)
  let trimmed =
    list.repeat(Nil, list.length(resident) + 1)
    |> list.index_map(fn(_, count) { count })
    |> list.find(fn(count) {
      held - total(list.take(resident, count)) <= limits.budget_kb
    })
    |> fn(found) {
      case found {
        Ok(count) -> list.take(resident, count)
        Error(Nil) -> resident
      }
    }
  list.append(expired, trimmed)
}

pub fn the_reaper_releases_what_its_contract_says_in_order_test() -> Nil {
  albedo_property.run(2000, pool(), fn(generated) {
    let #(candidates, limits) = generated
    assert reaper.victims(candidates, limits) == expected(candidates, limits)
  })
}
